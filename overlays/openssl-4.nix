{
  meta = {
    reason = "eden needs OpenSSL 4.0.0 or newer and nixpkgs' default openssl is OpenSSL 3, so the build finds none and tries to download one";
  };
  dropWhenBuilds = pkgs: pkgs.eden;
  overlay = final: prev: {
    eden = prev.eden.override { openssl = final.openssl_4_1; };
  };
}
