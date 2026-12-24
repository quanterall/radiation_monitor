# The map and embed loader as static files; /api/ proxied to the backend.
FROM nginx:1.27-alpine
COPY docker/nginx.conf /etc/nginx/conf.d/default.conf
COPY apps/radmon/priv/www/ /usr/share/nginx/html/
