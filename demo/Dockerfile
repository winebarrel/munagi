# syntax=docker/dockerfile:1
#
# munagi demo image: PostgreSQL + munagi + sample Schemafiles.
# Build from the repo root:
#   docker build -f demo/Dockerfile -t munagi-demo .
# Run:
#   docker run --rm -it munagi-demo
#
# munagi is built from the source here with Spinel. The build stage runs the
# same Debian release as the postgres image, so the binary finds the glibc it
# was linked against.
FROM ruby:4.0-trixie AS build
ARG SPINEL_VERSION=2026.11.29
RUN git clone --depth 1 --branch "${SPINEL_VERSION}" https://github.com/matz/spinel.git /spinel && \
    make -C /spinel deps && \
    make -C /spinel -j"$(nproc)"
WORKDIR /src
COPY Makefile munagi.rb /src/
COPY lib/ /src/lib/
COPY ext/ /src/ext/
RUN make SPINEL_DIR=/spinel && ./munagi version

FROM postgres:19
RUN apt-get update && \
    apt-get install -y --no-install-recommends sudo vim less bat && \
    rm -rf /var/lib/apt/lists/* && \
    ln -s /usr/bin/batcat /usr/local/bin/bat && \
    echo 'postgres ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/postgres-nopasswd && \
    chmod 0440 /etc/sudoers.d/postgres-nopasswd && \
    printf "alias ll='ls -lF'\nalias vi='vim'\nexport LESSOPEN='| bat --color=always -pp %%s'\nexport LESS='-R'\n" > /var/lib/postgresql/.bashrc && \
    printf "syntax on\nautocmd BufRead,BufNewFile Schemafile,*.schema set filetype=ruby\n" > /var/lib/postgresql/.vimrc && \
    chown postgres:postgres /var/lib/postgresql/.bashrc /var/lib/postgresql/.vimrc

COPY --from=build /src/munagi /usr/local/bin/munagi
COPY demo/entrypoint.sh /entrypoint.sh
COPY demo/manual.txt demo/database.yml demo/current.schema demo/Schemafile /demo/
RUN chmod +x /entrypoint.sh && chown -R postgres:postgres /demo

ENV PGHOST=/var/run/postgresql \
    PGUSER=postgres \
    PGDATABASE=demo \
    PGDATA=/var/lib/postgresql/data \
    MUNAGI_CONFIG=/demo/database.yml

WORKDIR /demo
USER postgres

# Initialise the cluster and apply current.schema at build time so every
# `docker run --rm` starts from the same instant-ready state.
RUN initdb -D "$PGDATA" >/dev/null && \
    pg_ctl -D "$PGDATA" -l /tmp/init.log start && \
    until pg_isready -q; do sleep 0.1; done && \
    createdb demo && \
    munagi apply -f current.schema && \
    psql -v ON_ERROR_STOP=1 -q -c "INSERT INTO users (email, name, created_at, updated_at) VALUES ('alice@example.com', 'Alice', now(), now()), ('bob@example.com', 'Bob', now(), now())" && \
    pg_ctl -D "$PGDATA" -m fast stop

# Source revision this image was built from (set in CI). Placed last so it
# does not invalidate the cache of the expensive layers above.
ARG MUNAGI_REVISION
ENV MUNAGI_REVISION=${MUNAGI_REVISION}

ENTRYPOINT ["/entrypoint.sh"]
CMD ["bash"]
