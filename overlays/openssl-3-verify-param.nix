{
  meta = {
    reason = "eden calls OpenSSL 4's SSL_set1_dnsname and SSL_set1_ipaddr while its build accepts OpenSSL 3, and nixpkgs builds it with OpenSSL 3; the patch reaches the same verification parameters through calls OpenSSL 3 and 4 share";
    upstream = "https://git.eden-emu.dev/eden-emu/eden/pulls/4855";
    owns = [ "openssl-3-verify-param.patch" ];
  };
  dropWhenBuilds = pkgs: pkgs.eden;
  overlay = _final: prev: {
    eden = prev.eden.overrideAttrs (o: {
      patches = (o.patches or [ ]) ++ [ ../openssl-3-verify-param.patch ];
    });
  };
}
