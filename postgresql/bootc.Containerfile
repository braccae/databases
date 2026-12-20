FROM ghcr.io/braccae/alma:latest

RUN dnf install -y \
    https://download.postgresql.org/pub/repos/yum/reporpms/EL-10-$(uname -m)/pgdg-redhat-repo-latest.noarch.rpm
    # https://download.postgresql.org/pub/repos/yum/reporpms/non-free/EL-10-$(uname -m)/pgdg-redhat-nonfree-repo-latest.noarch.rpm

# RUN dnf search -y postgresql && exit 1

# PostgreSQL 18 is the old cluster and is kept only for the migration window,
# PostgreSQL 19 is the new cluster. jsquery_19 is not (yet) published for
# EL-10 in the PGDG repository, so only jsquery_18 is installed.
RUN dnf install -y \
    postgresql18-server \
    postgresql18-contrib \
    postgresql18 \
    pgagent_18 \
    pgvector_18 \
    jsquery_18 \
    pguri_18 \
    pgpdf_18 \
    mysql_fdw_18 \
    postgresql19-server \
    postgresql19-contrib \
    postgresql19 \
    pgagent_19 \
    pgvector_19 \
    pguri_19 \
    pgpdf_19 \
    mysql_fdw_19 \
    pgbackrest

# Automatic 18 -> 19 upgrade, run by pg-auto-upgrade.service before
# postgresql-19.service starts.
COPY postgresql/pg-auto-upgrade.sh /usr/local/bin/pg-auto-upgrade.sh
COPY postgresql/pg-auto-upgrade.service /usr/lib/systemd/system/pg-auto-upgrade.service
COPY postgresql/postgresql-19.service.d/10-pg-auto-upgrade.conf /usr/lib/systemd/system/postgresql-19.service.d/10-pg-auto-upgrade.conf

RUN chmod 0755 /usr/local/bin/pg-auto-upgrade.sh \
 && install -d -o postgres -g postgres -m 0700 /var/lib/pgsql/18 /var/lib/pgsql/19 \
 && systemctl enable postgresql-19.service \
 && systemctl disable postgresql-18.service

RUN dnf clean all

RUN bootc container lint
