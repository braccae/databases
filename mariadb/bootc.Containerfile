FROM ghcr.io/braccae/alma:latest

RUN dnf install -y \
        mariadb \
        mariadb-server \
        mariadb-backup && \
    dnf clean all

RUN mkdir -p /var/lib/mysql && \
    chown -R mysql:mysql /var/lib/mysql && \
    if [ ! -d /var/lib/mysql/mysql ]; then \
        mariadb-install-db --user=mysql --datadir=/var/lib/mysql; \
    fi && \
    chown -R mysql:mysql /var/lib/mysql && \
    systemctl enable mariadb

RUN bootc container lint
