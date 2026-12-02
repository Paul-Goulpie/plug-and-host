# WordPress image: official image + msmtp for outgoing mail + reverse proxy
# awareness. WordPress files live in the mounted /var/www/html.
# Build context: images/ (to reach common/).
ARG WORDPRESS_TAG=php8.2-apache
FROM wordpress:${WORDPRESS_TAG}

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends msmtp; \
    rm -rf /var/lib/apt/lists/*; \
    a2enmod remoteip headers

COPY wordpress/php.ini $PHP_INI_DIR/conf.d/zz-site.ini
COPY common/reverse-proxy.conf /etc/apache2/conf-enabled/zz-reverse-proxy.conf
COPY common/msmtp-setup common/mail-guard /usr/local/bin/

ENV SITE_HOSTNAME=localhost

ENTRYPOINT ["msmtp-setup", "docker-entrypoint.sh"]
CMD ["apache2-foreground"]
