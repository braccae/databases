FROM ghcr.io/braccae/alma:latest

RUN curl -fsSL https://repos.influxdata.com/influxdata-archive.key \
        -o /etc/pki/rpm-gpg/RPM-GPG-KEY-influxdata && \
    chmod 0644 /etc/pki/rpm-gpg/RPM-GPG-KEY-influxdata && \
    rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-influxdata && \
    printf '%s\n' \
        '[influxdata]' \
        'name=InfluxData Repository - Stable' \
        'baseurl=https://repos.influxdata.com/stable/$basearch/main' \
        'enabled=1' \
        'gpgcheck=1' \
        'gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-influxdata' \
        > /etc/yum.repos.d/influxdata.repo

RUN dnf install -y influxdb3-core && \
    dnf clean all && \
    rm -rf /var/cache/dnf/* /var/log/dnf*.log /var/log/hawkey.log

RUN printf '%s\n' \
        'u influxdb3 - "InfluxDB 3 Core" /var/lib/influxdb3 /bin/false' \
        > /usr/lib/sysusers.d/influxdb3.conf && \
    printf '%s\n' \
        'd /var/lib/influxdb3 0755 influxdb3 influxdb3 -' \
        'd /var/lib/influxdb3/data 0750 influxdb3 influxdb3 -' \
        'd /var/lib/influxdb3/plugins 0750 influxdb3 influxdb3 -' \
        'd /var/log/influxdb3 0755 influxdb3 influxdb3 -' \
        'd /var/lib/influxdata-archive-keyring 0755 root root -' \
        > /usr/lib/tmpfiles.d/influxdb3.conf && \
    install -d -o root -g influxdb3 -m 0755 /etc/influxdb3 && \
    install -d -o influxdb3 -g influxdb3 -m 0755 /var/lib/influxdb3 /var/log/influxdb3 && \
    install -d -o influxdb3 -g influxdb3 -m 0750 /var/lib/influxdb3/data /var/lib/influxdb3/plugins && \
    if [ ! -f /etc/influxdb3/influxdb3-core.conf ] && [ -f /usr/share/influxdb3/influxdb3-core.conf ]; then \
        sed -e 's,^#data-dir=.*,data-dir="/var/lib/influxdb3/data",' \
            -e 's,^#plugin-dir=.*,plugin-dir="/var/lib/influxdb3/plugins",' \
            -e 's,^#object-store=.*,object-store="file",' \
            -e 's,^#node-id=.*,node-id="primary-node",' \
            /usr/share/influxdb3/influxdb3-core.conf > /etc/influxdb3/influxdb3-core.conf && \
        chown root:influxdb3 /etc/influxdb3/influxdb3-core.conf && \
        chmod 0644 /etc/influxdb3/influxdb3-core.conf; \
    fi && \
    ln -sfn /usr/lib/influxdb3/influxdb3-core-generator /usr/lib/systemd/system-generators/influxdb3-core-generator && \
    systemctl enable influxdb3-core.service

RUN bootc container lint
