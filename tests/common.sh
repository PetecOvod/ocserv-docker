#!/usr/bin/env bash
# Shared by the tests that use host networking (sourced, not run).

# Write the image's ocserv.conf template, changed to listen on 127.0.0.1
# only, to the file $2; mount it over the original. CI runners may have
# something else on port 443 of another local address.
local_template() {
  docker run --rm --entrypoint cat "$1" /etc/ocserv/templates/ocserv.conf.tmpl > "$2"
  sed -i '1i listen-host = 127.0.0.1' "$2"
}
