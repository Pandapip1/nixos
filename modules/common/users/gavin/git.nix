{
  lib,
  pkgs,
  ...
}:
let
  oauthHelper =
    if pkgs.stdenv.hostPlatform.isDarwin then
      [
        "osxkeychain"
        (lib.getExe pkgs.git-credential-oauth)
      ]
    else
      [
        (lib.getExe' pkgs.gitFull "git-credential-libsecret")
        (lib.getExe pkgs.git-credential-oauth)
      ];
  gmailHelper =
    if pkgs.stdenv.hostPlatform.isDarwin then
      [
        "osxkeychain"
        (lib.getExe' pkgs.git-credential-email "git-credential-gmail")
      ]
    else
      [
        (lib.getExe' pkgs.gitFull "git-credential-libsecret")
        (lib.getExe' pkgs.git-credential-email "git-credential-gmail")
      ];
in
{
  home-manager.users.gavin = {
    programs.git = {
      enable = true;
      settings.user = {
        name = "Gavin John";
        email = "gavinnjohn@gmail.com";
      };
      settings = {
        credential = {
          "https://github.com".helper = oauthHelper;
          "https://gist.github.com".helper = oauthHelper;
          "https://gitlab.freedesktop.org".helper = oauthHelper;
          "https://gitlab.com".helper = oauthHelper;
          "https://codeberg.org".helper = oauthHelper;
          "https://code.videolan.org".helper = oauthHelper;
          "https://gitlab.gnome.org".helper = oauthHelper;
          "https://invent.kde.org".helper = oauthHelper;
          "https://salsa.debian.org".helper = oauthHelper;
          "https://bitbucket.org".helper = oauthHelper;

          "smtp://smtp.gmail.com:465".helper = gmailHelper;
        };
        sendemail = {
          smtpServer     = "smtp.gmail.com";
          smtpServerPort = 465;
          smtpEncryption = "ssl";
          smtpUser       = "gavinnjohn@gmail.com";
          smtpAuth       = "OAUTHBEARER";
        };
      };
      signing = {
        format = "openpgp";
        signByDefault = true;
      };
      maintenance.enable = true;
    };
  };
}
