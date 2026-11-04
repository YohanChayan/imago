# =============================================================================
#  Imago — one image, three targets. The same shape as arcadia's, intelcrypt's
#  and yhn-dev-side's, which run beside it on the same host.
#
#    dev   the local stack (docker-compose.yml): code mounted, edits are live
#    prod  PHP-FPM with the code and the client bundle baked in
#          (compose.prod.yml: im-app)
#    web   nginx with `public/` baked in, handing PHP to im-app
#
#  No `ssr` target: the kit ships no SSR entry (there is no resources/js/ssr.ts),
#  and the product sits behind a login, so there is nothing to pre-render.
#
#  All targets start from `base`, so local and production run the same PHP with
#  the same extensions and limits.
# =============================================================================

# ---- Node, borrowed into `base`: Wayfinder's Vite plugin runs `php artisan`,
#      so assets are built where PHP is.
FROM node:22-bookworm-slim AS node

# ---- base: PHP as production runs it ----------------------------------------
FROM php:8.5.12-fpm AS base

RUN apt-get update && apt-get install -y --no-install-recommends \
        git unzip zip \
        libicu-dev libzip-dev libonig-dev \
    && rm -rf /var/lib/apt/lists/*

# pcntl so long-running artisan commands stop cleanly on a signal. No GD or exif:
# photos are read and rendered in the browser and never reach the server. No
# `opcache`: PHP 8.5 builds it into the core, and asking to install it fails the
# build. pdo_sqlite ships with the image, which is what the test suite runs on.
RUN docker-php-ext-install -j"$(nproc)" \
        pdo_mysql intl mbstring pcntl zip

RUN printf 'memory_limit = 256M\n' > /usr/local/etc/php/conf.d/99-limits.ini

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

WORKDIR /var/www

# ---- dev: nothing baked in; the compose file mounts the code ------------------
FROM base AS dev

# ---- assets: the client bundle --------------------------------------------------
FROM base AS assets

COPY composer.json composer.lock ./
RUN composer install --no-dev --no-scripts --no-autoloader --no-interaction --prefer-dist

COPY package.json package-lock.json ./
RUN npm ci

COPY . .
RUN composer dump-autoload --optimize --no-dev \
    && npm run build

# ---- prod: the code, its vendor and the built assets ----------------------------
FROM base AS prod

RUN printf 'opcache.enable=1\nopcache.validate_timestamps=0\nopcache.memory_consumption=128\n' \
        > /usr/local/etc/php/conf.d/98-opcache.ini

COPY composer.json composer.lock ./
RUN composer install --no-dev --no-scripts --no-autoloader --no-interaction --prefer-dist

COPY . .
COPY --from=assets /var/www/public/build ./public/build

# `public/storage` is what `storage:link` would make, relative so it resolves in
# `web` too, where the same volume is mounted at the same path.
RUN composer dump-autoload --optimize --no-dev \
    && ln -s ../storage/app/public public/storage \
    && chown -R www-data:www-data storage bootstrap/cache

COPY docker/prod/entrypoint.sh /usr/local/bin/entrypoint
COPY docker/prod/php-fpm.conf /usr/local/etc/php-fpm.d/zzz-pool.conf
ENTRYPOINT ["entrypoint"]
CMD ["php-fpm"]

USER www-data

# ---- web: nginx in front of im-app, serving the built `public/` --------------
FROM nginx:stable-alpine AS web

COPY docker/prod/nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=prod /var/www/public /var/www/public
