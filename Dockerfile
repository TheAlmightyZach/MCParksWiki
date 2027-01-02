FROM mediawiki:1.47.2-fpm

# System packages
# (LuaSandbox for Scribunto already ships with the official mediawiki image)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        cron \
        nginx \
        supervisor \
        unzip \
    && rm -rf /var/lib/apt/lists/* \
    && chown -Rf www-data:www-data /var/lib/nginx

COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer

# Extensions — kept before the config copy so config edits don't re-clone everything
COPY config/var/www/html/composer.local.json /var/www/html/
COPY scripts/extensionInstaller.sh /tmp/extensionInstaller.sh
RUN bash /tmp/extensionInstaller.sh && rm /tmp/extensionInstaller.sh

# Config files and runtime scripts
COPY config /
COPY LocalSettings.php /var/www/html/LocalSettings.php
COPY scripts /scripts
RUN rm -f /scripts/extensionInstaller.sh && \
    chmod +x /scripts/*.sh && \
    chown -R www-data:www-data /scripts && \
    chmod 644 /etc/cron.d/cron

EXPOSE 80

# Goes through nginx, PHP and the database. The long start period covers the sitemap build on start
HEALTHCHECK --interval=1m --timeout=10s --start-period=5m --retries=3 \
    CMD curl -fsS -o /dev/null "http://127.0.0.1/api.php?action=query&meta=siteinfo&format=json" || exit 1

CMD ["/scripts/entrypoint.sh"]
