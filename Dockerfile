# syntax=docker/dockerfile:1
# check=error=true

# This Dockerfile is designed for production, not development. Use with Kamal or build'n'run by hand:
# docker build -t content_spiel .
# docker run -d -p 80:80 -e RAILS_MASTER_KEY=<value from config/master.key> --name content_spiel content_spiel

# For a containerized dev environment, see Dev Containers: https://guides.rubyonrails.org/getting_started_with_devcontainer.html

# Make sure RUBY_VERSION matches the Ruby version in .ruby-version
ARG RUBY_VERSION=3.4.13
FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base

# Rails app lives here
WORKDIR /rails

# Install base packages. restic sends the backups (bin/backup), and the
# Postgres client's major must be at least the server's (the site template runs
# Postgres 17), which test/lib/backup_image_test.rb holds; the base image is
# Debian 13 (trixie), whose packages are restic 0.18 and Postgres 17.
# util-linux (Essential, so already there) is named for ionice, which with
# coreutils' nice starts a backup's tools at low CPU and disk priority.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y curl libjemalloc2 libvips libheif-plugin-aomenc postgresql-client-17 restic util-linux && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Set production environment variables and enable jemalloc for reduced memory usage and latency.
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so"

# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libpq-dev libvips libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install application gems
COPY vendor/* ./vendor/
COPY Gemfile Gemfile.lock ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    # -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
    bundle exec bootsnap precompile -j 1 --gemfile

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times.
# -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
RUN bundle exec bootsnap precompile -j 1 app/ lib/

# Precompiling assets for production without requiring secret RAILS_MASTER_KEY
#
# This builds the DEFAULT theme's stylesheet and stamps it "default"
# (lib/theme_css.rb). A site with a theme of its own builds an image FROM
# this one, copies its theme folder beside the application, sets THEME_PATH,
# checks the folder and runs this same command again:
#
#   FROM <this image>
#   ENV THEME_PATH=/rails/site-theme
#   COPY --chown=1000:1000 theme/ /rails/site-theme/
#   RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails theme:check && \
#       SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:clobber assets:precompile
#
# The stylesheet, the digested assets and the import map are all made here,
# at build time, which is why a theme is an image layer and never a mounted
# volume (docs/reference/theming.md, "Deployment"). Both commands carry
# SECRET_KEY_BASE_DUMMY: each starts production, and a build has no secret.
# `assets:clobber` takes the default theme's digested files away first. The
# check goes first: it says everything that is wrong with the folder in
# sentences, where the precompile under a folder the application does not
# start under ends in an exception's trace.
RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile




# Final stage for app image
FROM base

# Run and own only the runtime files as a non-root user for security
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash
USER 1000:1000

# Copy built artifacts: gems, application
COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

# `contentspiel` (bin/contentspiel) is on PATH, so the wrapper a person
# installs can run `docker run ... <image> contentspiel ARGS` from any working
# directory (it runs from /site, the site's folder): that name on PATH is the
# one promise between the wrapper and the image. /rails/bin goes LAST, so
# nothing in it (`setup`, `dev`, `ci`) ever stands in for a system command.
ENV PATH="${PATH}:/rails/bin"

# Entrypoint prepares the database for the server, and for `contentspiel`
# hands the command over untouched.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
EXPOSE 80
CMD ["./bin/thrust", "./bin/rails", "server"]
