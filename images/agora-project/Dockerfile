# Runtime image for Agora-Project (Omnispace): PHP + Apache.
#
# The application code and its DATAS directory are mounted at
# /var/www/html: they are site data, upgraded with Agora's own procedure
# (git), so a single image serves every instance.
# Build context: images/ (to reach common/).
ARG PHP_VERSION=8.2
FROM php:${PHP_VERSION}-apache-bookworm

# PHP extensions used by Agora: the set of the previous VPS install, plus
# intl (IntlDateFormatter, required by the file module since v26).
# Build dependencies are removed afterwards, keeping only the shared
# libraries the extensions link against (pattern of the official images).
RUN set -eux; \
    savedAptMark="$(apt-mark showmanual)"; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        libfreetype6-dev libjpeg62-turbo-dev libpng-dev libwebp-dev \
        libicu-dev libldap2-dev libxslt1-dev libzip-dev; \
    docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp; \
    docker-php-ext-configure ldap --with-libdir="lib/$(dpkg-architecture --query DEB_BUILD_MULTIARCH)"; \
    docker-php-ext-install -j"$(nproc)" \
        calendar exif gd gettext intl ldap mysqli opcache pdo_mysql sockets xsl zip; \
    apt-mark auto '.*' > /dev/null; \
    apt-mark manual $savedAptMark; \
    find /usr/local/lib/php/extensions -type f -name '*.so' -exec ldd '{}' + \
        | awk '/=>/ { so = $(NF-1); if (index(so, "/usr/local/") == 1) { next }; gsub("^/(usr/)?", "", so); printf "*%s\n", so }' \
        | sort -u | xargs -r dpkg-query --search | cut -d: -f1 | sort -u | xargs -rt apt-mark manual; \
    apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
    apt-get install -y --no-install-recommends msmtp; \
    rm -rf /var/lib/apt/lists/*

# mysqldump: Agora backs up its database before applying a schema update
# (DbUpdate) and offers a database backup to administrators.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends mariadb-client; \
    rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"; \
    a2enmod remoteip headers rewrite expires

COPY agora-project/php.ini $PHP_INI_DIR/conf.d/zz-agora.ini
COPY common/reverse-proxy.conf /etc/apache2/conf-enabled/zz-reverse-proxy.conf
COPY agora-project/webdav-nextcloud.conf /etc/apache2/conf-enabled/zz-webdav-nextcloud.conf
COPY common/msmtp-setup common/mail-guard /usr/local/bin/

ENV SITE_HOSTNAME=localhost

ENTRYPOINT ["msmtp-setup", "docker-php-entrypoint"]
CMD ["apache2-foreground"]
