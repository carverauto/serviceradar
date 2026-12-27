Name:           serviceradar-nats
Version:        %{version}
Release:        %{release}%{?dist}
Summary:        ServiceRadar NATS JetStream service
License:        Proprietary

BuildRequires:  systemd-rpm-macros
Requires:       systemd
%{?systemd_requires}

%description
NATS JetStream (Message Broker, KV) service for ServiceRadar monitoring system.

%install
# Create directories in the buildroot
mkdir -p %{buildroot}/usr/bin
mkdir -p %{buildroot}/lib/systemd/system
mkdir -p %{buildroot}/var/lib/nats/jetstream
mkdir -p %{buildroot}/var/log/nats
mkdir -p %{buildroot}/etc/nats
mkdir -p %{buildroot}/etc/serviceradar

# Install files into the buildroot
install -m 755 %{_builddir}/nats-server %{buildroot}/usr/bin/nats-server
install -m 644 %{_sourcedir}/build/packaging/nats/systemd/serviceradar-nats.service %{buildroot}/lib/systemd/system/serviceradar-nats.service
install -m 644 %{_sourcedir}/build/packaging/nats/config/nats-server.conf %{buildroot}/etc/nats/nats-server.conf
install -m 644 %{_sourcedir}/build/packaging/nats/config/jetstream-sizes.env %{buildroot}/etc/serviceradar/jetstream-sizes.env

%files
%attr(0755, nats, nats) /usr/bin/nats-server
%config(noreplace) %attr(0644, nats, nats) /etc/nats/nats-server.conf
%config(noreplace) %attr(0644, root, root) /etc/serviceradar/jetstream-sizes.env
%attr(0644, root, root) /lib/systemd/system/serviceradar-nats.service
%dir %attr(0755, nats, nats) /var/lib/nats
%dir %attr(0755, nats, nats) /var/lib/nats/jetstream
%dir %attr(0755, nats, nats) /var/log/nats

%pre
# Create nats user if it doesn't exist
if ! getent group nats >/dev/null; then
    groupadd --system nats
fi
if ! id -u nats >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin --gid nats nats
fi

%post
%systemd_post serviceradar-nats.service

# What /var/lib, /var/log and /etc resolve to is trusted: only root can change it, and
# root may have made one of them, or /var, a link. It is resolved once, here. The rest
# of a path is not trusted, because the nats or the serviceradar account may be able to
# replace entries there, so in_dir compares it literally.
real_lib_dir="$(cd -P /var/lib && /bin/pwd -P)/nats" || exit 1
real_log_dir="$(cd -P /var/log && /bin/pwd -P)/nats" || exit 1
real_config_dir="$(cd -P /etc && /bin/pwd -P)/serviceradar" || exit 1

# in_dir DIR COMMAND...
# Run COMMAND on ".", from inside DIR, if the shell really is in DIR and not in the
# target of a link. Whatever happens to the path afterwards, the command reaches that
# directory. /bin/pwd asks the kernel where the shell is. The builtin is not used,
# because in bash it answers from the path name that cd was given.
in_dir() (
    dir="$1"
    shift
    case "$dir" in
        /var/lib/nats*) expected="$real_lib_dir${dir#/var/lib/nats}" ;;
        /var/log/nats*) expected="$real_log_dir${dir#/var/log/nats}" ;;
        /etc/serviceradar*) expected="$real_config_dir${dir#/etc/serviceradar}" ;;
        *)
            echo "Error: $dir is not in a prepared directory" >&2
            exit 1
            ;;
    esac
    cd -P "$dir" || exit 1
    if [ "$(/bin/pwd -P)" != "$expected" ]; then
        echo "Error: refusing symlinked $dir" >&2
        exit 1
    fi
    "$@" .
)

# exact_mode MODE .
# chmod keeps the set-user-ID and set-group-ID bits of a directory for a numeric mode.
exact_mode() {
    chmod "$1" "$2" && chmod ug-s "$2"
}

# hold_nats_dir DIR MODE
# The nats account owns /var/lib/nats and /var/log/nats, and a server that uses them
# may be running. Hold each as root while entries in it change, then give it to nats
# with mode 750, also when this script stops early. MODE is the mode meanwhile. It is
# set before the owner changes, so that the server can reach its store all the time,
# and again after that, because until then the nats account can change it.
held_nats_dirs=""
hold_nats_dir() {
    if [ -L "$1" ]; then
        echo "Error: refusing symlinked $1" >&2
        exit 1
    fi
    mkdir -p "$1" || exit 1
    held_nats_dirs="$1 $held_nats_dirs"
    in_dir "$1" exact_mode "$2" || exit 1
    in_dir "$1" chown root:root || exit 1
    in_dir "$1" exact_mode "$2" || exit 1
}

# A directory stays held until it has been given to nats, so that the EXIT trap tries
# again.
release_nats_dirs() {
    pending_nats_dirs=""
    for nats_dir in $held_nats_dirs; do
        if ! { in_dir "$nats_dir" chown nats:nats && in_dir "$nats_dir" exact_mode 750; }; then
            pending_nats_dirs="$pending_nats_dirs $nats_dir"
        fi
    done
    held_nats_dirs="$pending_nats_dirs"
    [ -z "$held_nats_dirs" ]
}
trap 'release_nats_dirs || exit 1' EXIT
trap 'exit 1' HUP INT TERM

# Runs inside /var/log/nats. With noclobber a file is only created if nothing has its
# name, so an existing log is not truncated and a link is not followed.
prepare_nats_logs() {
    for nats_log in nats.log nats-error.log; do
        if [ -L "$nats_log" ]; then
            echo "Error: refusing symlinked /var/log/nats/$nats_log" >&2
            exit 1
        fi
        if [ -e "$nats_log" ] && [ ! -f "$nats_log" ]; then
            echo "Error: refusing /var/log/nats/$nats_log, which is not a regular file" >&2
            exit 1
        fi
        [ -e "$nats_log" ] || (set -C && : > "$nats_log") || exit 1
        chown -h nats:nats "$nats_log" || exit 1
        chmod 750 "$nats_log" || exit 1
    done
}

# Prepare the directories before the service starts. systemd would create missing log
# files as root when it starts the unit, and the server could not open them.
hold_nats_dir /var/lib/nats 711
if [ -L /var/lib/nats/jetstream ]; then
    echo "Error: refusing symlinked /var/lib/nats/jetstream" >&2
    exit 1
fi
mkdir -p /var/lib/nats/jetstream || exit 1
in_dir /var/lib/nats/jetstream chown nats:nats || exit 1
in_dir /var/lib/nats/jetstream exact_mode 750 || exit 1
hold_nats_dir /var/log/nats 750
in_dir /var/log/nats prepare_nats_logs || exit 1
# What the package prepares has its owner by now. The rest is the server's own files,
# and a server that runs can remove one while chown walks the tree, which makes chown
# fail. That must not stop an upgrade.
chown -h -R nats:nats /var/lib/nats /var/log/nats ||
    echo "Warning: could not change the owner of every file of the NATS server" >&2
release_nats_dirs || exit 1

if [ $1 -eq 1 ]; then
    systemctl enable --now serviceradar-nats.service >/dev/null 2>&1 || :
else
    systemctl try-restart serviceradar-nats.service >/dev/null 2>&1 || :
fi

# Add nats user to serviceradar group if it exists
if getent group serviceradar >/dev/null; then
    usermod -aG serviceradar nats
fi
# Allow nats user to read the ServiceRadar certificates if they exist
for path in /etc/serviceradar /etc/serviceradar/certs; do
    if [ -L "$path" ]; then
        echo "Error: refusing symlinked $path" >&2
        exit 1
    fi
done
if [ -d /etc/serviceradar/certs ]; then
    in_dir /etc/serviceradar/certs chmod 750 || exit 1
fi
chmod 755 /usr/bin/nats-server

# Enable and start service
systemctl daemon-reload
systemctl enable serviceradar-nats.service
systemctl start serviceradar-nats.service || true

%preun
%systemd_preun serviceradar-nats.service

%postun
%systemd_postun_with_restart serviceradar-nats.service