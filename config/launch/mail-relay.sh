#!/bin/sh
set -eu
# Support nginx packages with either a built-in or a dynamic stream module.
{
  if [ -f /usr/lib/nginx/modules/ngx_stream_module.so ]; then
    echo 'load_module /usr/lib/nginx/modules/ngx_stream_module.so;'
  fi
  cat /launch/mail-relay.conf
} >/tmp/nginx.conf
exec nginx -c /tmp/nginx.conf -g 'daemon off;'
