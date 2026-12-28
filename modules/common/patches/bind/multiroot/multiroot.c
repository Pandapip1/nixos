/*
 * multiroot: answer each recursive query from one of several DNS roots.
 *
 * Load it into the client-facing view ("plugin query ...") of a BIND built
 * with our local-resolver patch. That view resolves from its own root (the
 * ICANN root); every view configured with "root-context-priority" is a root
 * context of its own: its own resolver, cache, root hints and trust anchor,
 * not reachable by clients (match-clients { none; }). named gives the
 * client-facing view a reference to each context (dns_view_t.rootctx).
 *
 * For every recursive query (RD set, CD clear, recursion allowed, an
 * ordinary type, a name not under one of the view's own zones or forward
 * zones), the query is resolved in the client-facing view and in every
 * context, each validating only its own data against its own anchor. Each
 * outcome is one of: secure positive, secure negative (validated proof of
 * nonexistence), insecure positive/negative (provably unsigned), failure.
 * The priority context for the name is the context whose
 * root-context-priority names cover it (the longest match); for every
 * other name it is the client-facing view. Then:
 *
 *  1. one context answers secure positive: that context answers;
 *  2. several do: the priority context answers if it is one of them
 *     (logged), otherwise SERVFAIL;
 *  3. otherwise the priority context answers if its outcome is secure
 *     negative or insecure: an insecure answer counts only from there;
 *  4. otherwise a context with a secure negative answers (nonexistence
 *     proved, and nobody validated the name);
 *  5. otherwise (the priority context failed, nobody else proved
 *     anything) the priority context answers from its own stale data, or
 *     SERVFAIL naming why its fetch failed; it does not fetch again
 *     (NS_QUERYATTR_ROOTCTXFAILED, multiroot-failed-fetch.patch).
 *
 * "Answers" means the query continues in that view: the client's view is
 * switched to it, and BIND's ordinary query code builds the response from
 * that view's cache, AD bit included. A CNAME/DNAME chain is followed in
 * the chosen view only.
 */

#include <inttypes.h>
#include <stdbool.h>
#include <string.h>

#include <isc/async.h>
#include <isc/loop.h>
#include <isc/mem.h>
#include <isc/result.h>
#include <isc/stdtime.h>
#include <isc/util.h>

#include <dns/db.h>
#include <dns/fixedname.h>
#include <dns/forward.h>
#include <dns/message.h>
#include <dns/name.h>
#include <dns/rdataset.h>
#include <dns/rdatatype.h>
#include <dns/resolver.h>
#include <dns/result.h>
#include <dns/types.h>
#include <dns/view.h>
#include <dns/zone.h>
#include <dns/zt.h>

#include <ns/client.h>
#include <ns/hooks.h>
#include <ns/log.h>
#include <ns/query.h>
#include <ns/types.h>

typedef enum {
	MR_PENDING = 0,
	MR_FAIL,
	MR_INSECURE_NEG,
	MR_INSECURE_POS,
	MR_SECURE_NEG,
	MR_SECURE_POS,
} mr_outcome_t;

static const char *const outcome_names[] = {
	"pending", "fail", "insecure-negative", "insecure-positive",
	"secure-negative", "secure-positive",
};

typedef struct mr_query mr_query_t;

typedef struct mr_ctx {
	mr_query_t *query;
	dns_view_t *view;
	dns_fetch_t *fetch;
	dns_rdataset_t rdataset;
	dns_rdataset_t sigrdataset;
	isc_result_t result;
	mr_outcome_t outcome;
} mr_ctx_t;

struct mr_query {
	ns_hookasync_t hctx; /* handed to the query module */
	ns_hook_resume_t *rev;
	ns_client_t *client;
	isc_loop_t *loop;
	dns_fixedname_t fname;
	dns_name_t *qname;
	dns_rdatatype_t qtype;
	unsigned int nctx;
	unsigned int pending;
	bool canceled;
	mr_ctx_t ctx[1 + DNS_VIEW_MAXROOTCTX];
};

static void
mr_log(int level, const char *fmt, ...) ISC_FORMAT_PRINTF(2, 3);

static void
mr_log(int level, const char *fmt, ...) {
	va_list ap;

	va_start(ap, fmt);
	isc_log_vwrite(ns_lctx, NS_LOGCATEGORY_GENERAL, NS_LOGMODULE_HOOKS,
		       level, fmt, ap);
	va_end(ap);
}

/*
 * The outcome of one context's lookup: 'result' as dns_view_find() or a
 * fetch returns it, 'rdataset' the answer (or the negative-cache entry).
 */
static mr_outcome_t
classify(isc_result_t result, dns_rdataset_t *rdataset) {
	bool positive;

	switch (result) {
	case ISC_R_SUCCESS:
	case DNS_R_CNAME:
	case DNS_R_DNAME:
		positive = true;
		break;
	case DNS_R_NCACHENXDOMAIN:
	case DNS_R_NCACHENXRRSET:
	case DNS_R_NXDOMAIN:
	case DNS_R_NXRRSET:
		positive = false;
		break;
	default:
		return MR_FAIL;
	}

	if (!dns_rdataset_isassociated(rdataset)) {
		return MR_FAIL;
	}
	if (rdataset->trust >= dns_trust_secure) {
		return positive ? MR_SECURE_POS : MR_SECURE_NEG;
	}
	/* Validated as provably insecure (or never needing validation). */
	if (rdataset->trust >= dns_trust_answer) {
		return positive ? MR_INSECURE_POS : MR_INSECURE_NEG;
	}
	/* Pending: not validated. */
	return MR_FAIL;
}

static void
release_rdatasets(mr_ctx_t *c) {
	if (dns_rdataset_isassociated(&c->rdataset)) {
		dns_rdataset_disassociate(&c->rdataset);
	}
	if (dns_rdataset_isassociated(&c->sigrdataset)) {
		dns_rdataset_disassociate(&c->sigrdataset);
	}
}

/*
 * Whether 'name' belongs to the client-facing view itself: under one of its
 * zones (authoritative, empty zones) or forward zones (.onion, the captive
 * portal probes). Such names are never sent to another root.
 */
static bool
is_local(dns_view_t *view, const dns_name_t *name) {
	dns_zone_t *zone = NULL;
	dns_forwarders_t *fwd = NULL;
	isc_result_t result;
	bool local = false;

	result = dns_view_findzone(view, name, 0, &zone);
	if (result == ISC_R_SUCCESS || result == DNS_R_PARTIALMATCH) {
		local = true;
	}
	if (zone != NULL) {
		dns_zone_detach(&zone);
	}
	if (local) {
		return true;
	}

	if (view->fwdtable != NULL) {
		result = dns_fwdtable_find(view->fwdtable, name, &fwd);
		if (result == ISC_R_SUCCESS || result == DNS_R_PARTIALMATCH) {
			local = !dns_name_equal(&fwd->name, dns_rootname);
		}
		if (fwd != NULL) {
			dns_forwarders_detach(&fwd);
		}
	}
	return local;
}

/*
 * Index of the priority context for 'name': the context whose priority
 * names cover it most specifically; 0 (the client-facing view) otherwise.
 */
static unsigned int
priority_context(const mr_query_t *q) {
	unsigned int best = 0, bestlabels = 0;

	for (unsigned int i = 1; i < q->nctx; i++) {
		dns_view_t *view = q->ctx[i].view;
		for (unsigned int j = 0; j < view->nrootctx_priority; j++) {
			const dns_name_t *prio = view->rootctx_priority[j];
			unsigned int labels = dns_name_countlabels(prio);
			if (dns_name_issubdomain(q->qname, prio) &&
			    labels > bestlabels)
			{
				best = i;
				bestlabels = labels;
			}
		}
	}
	return best;
}

/*
 * The combining rules (see the top of this file). Returns the index of the
 * context to answer, or -1 for SERVFAIL.
 */
static int
decide(const mr_query_t *q, unsigned int prio) {
	unsigned int npositive = 0, positive = 0;

	for (unsigned int i = 0; i < q->nctx; i++) {
		if (q->ctx[i].outcome == MR_SECURE_POS) {
			npositive++;
			positive = i;
		}
	}
	if (npositive == 1) {
		return (int)positive;
	}
	if (npositive > 1) {
		return q->ctx[prio].outcome == MR_SECURE_POS ? (int)prio : -1;
	}

	switch (q->ctx[prio].outcome) {
	case MR_SECURE_NEG:
	case MR_INSECURE_POS:
	case MR_INSECURE_NEG:
		return (int)prio;
	default:
		break;
	}

	for (unsigned int i = 0; i < q->nctx; i++) {
		if (q->ctx[i].outcome == MR_SECURE_NEG) {
			return (int)i;
		}
	}

	/* Let the priority context's own query processing settle it. */
	return (int)prio;
}

static void
finish(mr_query_t *q) {
	ns_client_t *client = q->client;
	char namebuf[DNS_NAME_FORMATSIZE];
	char typebuf[DNS_RDATATYPE_FORMATSIZE];
	char outcomes[256] = "";
	unsigned int prio;
	int winner;

	if (q->canceled) {
		/* ns_query_cancel() cleared hookactx: the resume cleans up. */
		isc_async_run(q->loop, q->rev->cb, q->rev);
		return;
	}

	prio = priority_context(q);
	winner = decide(q, prio);

	dns_name_format(q->qname, namebuf, sizeof(namebuf));
	dns_rdatatype_format(q->qtype, typebuf, sizeof(typebuf));
	for (unsigned int i = 0; i < q->nctx; i++) {
		size_t len = strlen(outcomes);
		snprintf(outcomes + len, sizeof(outcomes) - len,
			 "%s%s=%s%s%s%s%s", i == 0 ? "" : " ",
			 q->ctx[i].view->name,
			 outcome_names[q->ctx[i].outcome],
			 q->ctx[i].outcome == MR_FAIL ? "(" : "",
			 q->ctx[i].outcome == MR_FAIL
				 ? isc_result_totext(q->ctx[i].result)
				 : "",
			 q->ctx[i].outcome == MR_FAIL ? ")" : "",
			 i == prio ? "(priority)" : "");
	}

	unsigned int npositive = 0;
	for (unsigned int i = 0; i < q->nctx; i++) {
		if (q->ctx[i].outcome == MR_SECURE_POS) {
			npositive++;
		}
	}

	if (winner < 0) {
		mr_log(ISC_LOG_NOTICE,
		       "multiroot: %s/%s: several roots validate it and none "
		       "has priority (%s): SERVFAIL",
		       namebuf, typebuf, outcomes);
		/* Resume as canceled: the query module answers SERVFAIL. */
		LOCK(&client->query.fetchlock);
		client->query.hookactx = NULL;
		UNLOCK(&client->query.fetchlock);
		isc_async_run(q->loop, q->rev->cb, q->rev);
		return;
	}

	mr_log(npositive > 1 ? ISC_LOG_INFO : ISC_LOG_DEBUG(1),
	       "multiroot: %s/%s: %s: answered from %s", namebuf, typebuf,
	       outcomes, q->ctx[winner].view->name);

	if (q->ctx[winner].outcome == MR_FAIL) {
		/* Its fetch failed: answer from its stale data only. */
		client->query.attributes |= NS_QUERYATTR_ROOTCTXFAILED;
		client->query.rootctx_result = q->ctx[winner].result;
	}
	if (winner == 0) {
		/* Stay in this view; the plugin lets the resumed query pass. */
		client->query.attributes |= NS_QUERYATTR_ROOTCTXDONE;
	} else {
		dns_view_t *old = client->view;
		client->view = NULL;
		dns_view_attach(q->ctx[winner].view, &client->view);
		dns_view_detach(&old);
	}
	isc_async_run(q->loop, q->rev->cb, q->rev);
}

static void
fetch_done(void *arg) {
	dns_fetchresponse_t *resp = arg;
	mr_ctx_t *c = resp->arg;
	mr_query_t *q = c->query;

	c->result = resp->result;
	c->outcome = q->canceled ? MR_FAIL
				 : classify(resp->result, &c->rdataset);
	if (resp->node != NULL) {
		dns_db_detachnode(resp->db, &resp->node);
	}
	if (resp->db != NULL) {
		dns_db_detach(&resp->db);
	}
	release_rdatasets(c);
	dns_resolver_destroyfetch(&c->fetch);
	dns_resolver_freefresp(&resp);

	INSIST(q->pending > 0);
	if (--q->pending == 0) {
		finish(q);
	}
}

/* Look 'q' up in context 'c': from its cache if it can, or start a fetch. */
static void
lookup(mr_query_t *q, mr_ctx_t *c) {
	dns_view_t *view = c->view;
	dns_fixedname_t ffound;
	dns_name_t *found = dns_fixedname_initname(&ffound);
	dns_db_t *db = NULL;
	dns_dbnode_t *node = NULL;
	unsigned int options = 0;
	isc_result_t result;

	result = dns_view_find(view, q->qname, q->qtype, isc_stdtime_now(), 0,
			       false, false, &db, &node, found, &c->rdataset,
			       &c->sigrdataset);
	if (node != NULL) {
		dns_db_detachnode(db, &node);
	}
	if (db != NULL) {
		dns_db_detach(&db);
	}
	c->outcome = classify(result, &c->rdataset);
	release_rdatasets(c);
	if (c->outcome != MR_FAIL) {
		c->result = result;
		return;
	}
	c->outcome = MR_PENDING;

	if (view->qminimization) {
		options |= DNS_FETCHOPT_QMINIMIZE;
		if (view->qmin_strict) {
			options |= DNS_FETCHOPT_QMIN_STRICT;
		}
	}
	q->pending++;
	result = dns_resolver_createfetch(
		view->resolver, q->qname, q->qtype, NULL, NULL, NULL, NULL, 0,
		options, 0, NULL, NULL, NULL, q->loop, fetch_done, c, NULL,
		&c->rdataset, &c->sigrdataset, &c->fetch);
	if (result != ISC_R_SUCCESS) {
		q->pending--;
		c->result = result;
		c->outcome = MR_FAIL;
	}
}

static void
cancel_async(ns_hookasync_t *hctx) {
	mr_query_t *q = hctx->private;

	q->canceled = true;
	for (unsigned int i = 0; i < q->nctx; i++) {
		if (q->ctx[i].fetch != NULL) {
			dns_resolver_cancelfetch(q->ctx[i].fetch);
		}
	}
}

static void
destroy_async(ns_hookasync_t **hctxp) {
	mr_query_t *q = (*hctxp)->private;

	*hctxp = NULL;
	for (unsigned int i = 0; i < q->nctx; i++) {
		INSIST(q->ctx[i].fetch == NULL);
		release_rdatasets(&q->ctx[i]);
		dns_view_detach(&q->ctx[i].view);
	}
	isc_mem_putanddetach(&q->hctx.mctx, q, sizeof(*q));
}

static void
finish_job(void *arg) {
	finish(arg);
}

static isc_result_t
start_async(query_ctx_t *qctx, isc_mem_t *mctx, void *arg, isc_loop_t *loop,
	    isc_job_cb cb, void *evarg, ns_hookasync_t **ctxp) {
	ns_client_t *client = qctx->client;
	mr_query_t *q = NULL;

	UNUSED(arg);

	q = isc_mem_get(mctx, sizeof(*q));
	*q = (mr_query_t){
		.hctx = {
			.cancel = cancel_async,
			.destroy = destroy_async,
		},
		.client = client,
		.loop = loop,
		.qtype = qctx->qtype,
	};
	q->hctx.private = q;
	isc_mem_attach(mctx, &q->hctx.mctx);
	q->qname = dns_fixedname_initname(&q->fname);
	dns_name_copy(client->query.qname, q->qname);

	q->rev = isc_mem_get(mctx, sizeof(*q->rev));
	*q->rev = (ns_hook_resume_t){
		.hookpoint = NS_QUERY_SETUP,
		.origresult = ISC_R_SUCCESS,
		.saved_qctx = qctx,
		.ctx = &q->hctx,
		.loop = loop,
		.cb = cb,
		.arg = evarg,
	};

	dns_view_attach(client->view, &q->ctx[0].view);
	for (unsigned int i = 0; i < client->view->nrootctx; i++) {
		dns_view_attach(client->view->rootctx[i], &q->ctx[i + 1].view);
	}
	q->nctx = 1 + client->view->nrootctx;

	for (unsigned int i = 0; i < q->nctx; i++) {
		mr_ctx_t *c = &q->ctx[i];
		c->query = q;
		dns_rdataset_init(&c->rdataset);
		dns_rdataset_init(&c->sigrdataset);
	}
	for (unsigned int i = 0; i < q->nctx; i++) {
		lookup(q, &q->ctx[i]);
	}
	if (q->pending == 0) {
		/* Everything was cached: decide once the caller has returned. */
		isc_async_run(loop, finish_job, q);
	}

	*ctxp = &q->hctx;
	return ISC_R_SUCCESS;
}

static bool
wanted(const query_ctx_t *qctx) {
	ns_client_t *client = qctx->client;
	dns_view_t *view = client->view;

	if (view == NULL || view->nrootctx == 0) {
		return false;
	}
	if ((client->query.attributes & NS_QUERYATTR_ROOTCTXDONE) != 0) {
		return false; /* resumed: this view was chosen */
	}
	if ((client->query.attributes & NS_QUERYATTR_RECURSIONOK) == 0 ||
	    (client->message->flags & DNS_MESSAGEFLAG_RD) == 0 ||
	    (client->message->flags & DNS_MESSAGEFLAG_CD) != 0)
	{
		return false;
	}
	if (client->message->rdclass != view->rdclass ||
	    dns_rdatatype_ismeta(qctx->qtype) ||
	    qctx->qtype == dns_rdatatype_rrsig ||
	    qctx->qtype == dns_rdatatype_sig || client->query.qname == NULL)
	{
		return false;
	}
	return !is_local(view, client->query.qname);
}

static ns_hookresult_t
query_setup_hook(void *arg, void *cbdata, isc_result_t *resp) {
	query_ctx_t *qctx = arg;

	UNUSED(cbdata);

	if (!wanted(qctx)) {
		return NS_HOOK_CONTINUE;
	}
	*resp = ISC_R_UNSET;
	/* On failure this answers SERVFAIL itself; either way, stop here. */
	(void)ns_query_hookasync(qctx, start_async, NULL);
	return NS_HOOK_RETURN;
}

/*
 * Mandatory plugin API functions.
 */

isc_result_t
plugin_register(const char *parameters, const void *cfg, const char *cfg_file,
		unsigned long cfg_line, isc_mem_t *mctx, isc_log_t *lctx,
		void *actx, ns_hooktable_t *hooktable, void **instp) {
	const ns_hook_t hook = { .action = query_setup_hook };

	UNUSED(parameters);
	UNUSED(cfg);
	UNUSED(actx);

	isc_log_write(lctx, NS_LOGCATEGORY_GENERAL, NS_LOGMODULE_HOOKS,
		      ISC_LOG_INFO, "registering 'multiroot' module from %s:%lu",
		      cfg_file, cfg_line);
	ns_hook_add(hooktable, mctx, NS_QUERY_SETUP, &hook);
	*instp = NULL;
	return ISC_R_SUCCESS;
}

isc_result_t
plugin_check(const char *parameters, const void *cfg, const char *cfg_file,
	     unsigned long cfg_line, isc_mem_t *mctx, isc_log_t *lctx,
	     void *actx) {
	UNUSED(parameters);
	UNUSED(cfg);
	UNUSED(cfg_file);
	UNUSED(cfg_line);
	UNUSED(mctx);
	UNUSED(lctx);
	UNUSED(actx);
	return ISC_R_SUCCESS;
}

void
plugin_destroy(void **instp) {
	*instp = NULL;
}

int
plugin_version(void) {
	return NS_PLUGIN_VERSION;
}
