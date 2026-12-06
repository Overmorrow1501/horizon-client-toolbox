## Build stage for the Horizon compatibility shim (see below), so the final image carries no compiler
FROM oraclelinux:9 AS shim
RUN dnf install -y gcc libX11-devel && mkdir -p /out && printf '%s\n' \
    '#include <X11/Xlib.h>' \
    '#include <errno.h>' \
    'int XSetModifierMapping(Display *d, XModifierKeymap *m) { (void)d; (void)m; return MappingSuccess; }' \
    'int iopl(int level) { if (level == 0) return 0; errno = EPERM; return -1; }' \
    > /tmp/horizon-compat.c && gcc -shared -fPIC -O2 -o /out/libhorizon-compat.so /tmp/horizon-compat.c

## Good Old stable release
FROM oraclelinux:9
LABEL maintainer="25981829+Overmorrow1501@users.noreply.github.com"
LABEL version="0.0.1"
# Update this URL as necessary
ENV URL="https://download3.omnissa.com/software/CART26FQ4_LIN64_RPMPKG_2512.1/Omnissa-Horizon-Client-2512-8.17.1-22261155021.x64.rpm"
## Browser mode: KasmVNC's own EL9 build (its perl deps come from CodeReady Builder)
ENV KASMVNC_URL="https://github.com/kasmtech/KasmVNC/releases/download/v1.5.2/kasmvncserver_oracle_9_1.5.2_x86_64.rpm"

RUN dnf update -y && \
    dnf install -y oracle-epel-release-el9  && \
    dnf install -y systemd sudo libxkbfile \
        atk at-spi2-atk gtk3 cairo gdk-pixbuf2 \
        libsecret usbutils opensc-0.23.0-6.el9 pcsc-lite \
        ccid openssl-libs openfortivpn wireguard-tools bash-completion openssh-clients && \
    dnf remove -y openssh-server && \
    dnf install -y $URL && \
    dnf install -y --enablerepo=ol9_codeready_builder $KASMVNC_URL openbox xorg-x11-utils xdotool nftables && \
    echo 'excludepkgs=opensc' >> /etc/dnf/dnf.conf \
    && dnf clean all && rm -rf /var/cache/dnf

## https://wiki.archlinux.org/title/Common_Access_Card
## Keep Omnissa's bundled OpenSSL 3.0: with the system 3.5 "View Certificate" aborts (CdkSsl_GetPublicKey).
## opensc is loaded into the client, so it is pinned to 0.23.0-6, the last EL9 build needing only OPENSSL_3.0.0.
RUN mkdir -p /usr/lib/omnissa/horizon/pkcs11/ \
    && ln -s /usr/lib64/pkcs11/opensc-pkcs11.so /usr/lib/omnissa/horizon/pkcs11/libopenscpkcs11.so

## Horizon needs GLIBCXX_3.4.30, EL9 has 3.4.29: use Omnissa's bundled libstdc++ for every process (not only via the launcher), then fail the build if the C++ ABI
## or opensc against Omnissa's OpenSSL still doesn't resolve
RUN echo /usr/lib/omnissa/gcc > /etc/ld.so.conf.d/omnissa-gcc.conf && ldconfig \
    && ! find /usr/lib/omnissa /usr/lib/pcoip /usr/lib/libclientSdkCPrimitive.so /usr/lib/libpcoip_client.so -type f \
         -exec ldd -r {} + 2>&1 | grep -E 'GLIBCXX|CXXABI' \
    && ! LD_LIBRARY_PATH=/usr/lib/omnissa ldd -r /usr/lib64/pkcs11/opensc-pkcs11.so 2>&1 | grep -E 'OPENSSL_|undefined'

## horizon-protocol calls XSetModifierMapping when a session starts; on Xwayland the resulting mapping change makes GDK
## abort the client (XKEYBOARD XkbGetMapChanges BadValue) and the session closes. Preload a no-op only into Horizon.
## Horizon also VERIFYs iopl(0) (dropping I/O privilege, hostinfoPosix.c) before starting horizon-protocol; podman's
## default seccomp blocks iopl, so outside a privileged container the client panics. Lowering to 0 is a no-op here; any
## other level is still refused.
## /usr/local/bin is ahead of /usr/bin in PATH, so this wrapper replaces the vendor launcher for `horizon-client`.
COPY --from=shim /out/libhorizon-compat.so /usr/local/lib/libhorizon-compat.so
## distrobox --root (1.8.x) does not pass XAUTHORITY in; fall back to the session's Xwayland cookie (GNOME, then KDE).
RUN printf '%s\n' '#!/bin/sh' \
    'export LD_PRELOAD=/usr/local/lib/libhorizon-compat.so${LD_PRELOAD:+:$LD_PRELOAD}' \
    'if [ -z "$XAUTHORITY" ]; then' \
    '    for f in /run/user/$(id -u)/.mutter-Xwaylandauth.* /run/user/$(id -u)/xauth_*; do' \
    '        [ -r "$f" ] && { export XAUTHORITY="$f"; break; }' \
    '    done' \
    'fi' \
    'exec /usr/bin/horizon-client "$@"' > /usr/local/bin/horizon-client \
    && chmod 755 /usr/local/bin/horizon-client

## pcsc - NEEDED FOR non root user https://www.reddit.com/r/redhat/comments/17qwtmb/rhel_pcsclite_unauthorized_pcsc_client/
RUN cat << EOF > /etc/polkit-1/rules.d/00-test.rules
    polkit.addRule(function(action, subject) {
    if (action.id == "org.debian.pcsc-lite.access_pcsc" &&
    subject.isInGroup("wheel")) {
    return polkit.Result.YES;
    }
    });
    polkit.addRule(function(action, subject) {
    if (action.id == "org.debian.pcsc-lite.access_card" &&
    subject.isInGroup("wheel")) {
    return polkit.Result.YES;
    }
    });
EOF

## The clipboard relay. Horizon claims the X CLIPBOARD selection ~300 ms before it has the text, serving a single space
## meanwhile and then filling in the real text in place with no second ownership event; Xvnc reads at +1 ms and never
## re-reads, so the host gets the space. The relay waits for the content to settle and republishes it, which both Xvnc
## and (in client mode) xwayland-satellite do forward. Unlike the other scripts here it is too large to write with
## printf, so it lives in the repo and is copied in. Needs nothing new: python3 and libX11.so.6 are already installed.
COPY horizon-clipboard-relay /usr/local/bin/horizon-clipboard-relay

## Horizon fetches the guest clipboard only when it loses its keyboard grab, i.e. when the pointer leaves its window -
## never in View > Full, and in Windowed only as the user leaves the tab, too late for the browser to write it. The
## nudge moves the :1 pointer off Horizon's window for 50 ms once input pauses, so every copy is published at once.
COPY horizon-clipboard-nudge /usr/local/bin/horizon-clipboard-nudge

## KasmVNC's page writes the server clipboard to the browser once; an unfocused tab refuses, the text is dropped, and the
## next click in the tab sends the host clipboard up, overwriting the VDI's copy too. The patch keeps a refused write and
## delivers it when the tab regains focus. Exact-string edits on the minified bundle: any anchor missing or doubled (a
## KasmVNC upgrade) fails the build, as does a second bundle.
COPY kasmvnc-clipboard-patch.py /tmp/kasmvnc-clipboard-patch.py
RUN set -- /usr/share/kasmvnc/www/assets/ui-*.js && [ $# -eq 1 ] && python3 /tmp/kasmvnc-clipboard-patch.py "$1" \
    && rm /tmp/kasmvnc-clipboard-patch.py

## Browser mode (horizon-toolbox.sh browser): Xvnc is the display and serves the web client on port 6901. The unit is
## not enabled, so distrobox --init and `start` never run it. No ~/.kasmpasswd = no login (the script writes one only
## when HORIZON_PASSWORD is set). -publicIP stops Xvnc from querying the internet for this host's address.
RUN printf '%s\n' '#!/bin/sh' \
    '[ -f "$HOME/.kasmpasswd" ] || noauth=-DisableBasicAuth' \
    'rm -f /tmp/.X1-lock /tmp/.X11-unix/X1   # left behind if a previous Xvnc was killed; this unit owns :1' \
    'Xvnc :1 -interface 0.0.0.0 -websocketPort 6901 -httpd /usr/share/kasmvnc/www -sslOnly 0 -SecurityTypes None \' \
    '    -rfbport 0 -publicIP 127.0.0.1 $noauth &' \
    'xvnc=$!' \
    'export DISPLAY=:1' \
    'until xprop -root >/dev/null 2>&1; do kill -0 $xvnc 2>/dev/null || exit 1; sleep 0.2; done' \
    'openbox &' \
    '# VDI -> host clipboard: republish Horizon'"'"'s selection once it has settled. Dies with the session.' \
    'horizon-clipboard-relay &' \
    '# and make Horizon publish the guest clipboard once input pauses (it only does so on losing its keyboard grab)' \
    'horizon-clipboard-nudge &' \
    '# exit when Xvnc is gone, so systemd restarts the whole session. Full screen: in window modes Horizon keeps the' \
    '# remote desktop at its start size; full screen follows the display, which follows the browser tab.' \
    'while kill -0 $xvnc 2>/dev/null; do horizon-client --desktopSize=full; sleep 2; done' \
    'exit 1' > /usr/local/bin/horizon-session \
    && chmod 755 /usr/local/bin/horizon-session /usr/local/bin/horizon-clipboard-relay /usr/local/bin/horizon-clipboard-nudge \
    && printf '%s\n' '[Unit]' 'Description=Horizon client in the browser for %i' \
       '[Service]' 'User=%i' 'WorkingDirectory=~' 'ExecStart=/usr/local/bin/horizon-session' 'Restart=on-failure' 'RestartSec=2' \
       > /etc/systemd/system/horizon-browser@.service \
    && sed -i 's|</applications>|<application class="Horizon-client" type="normal"><maximized>yes</maximized><decor>no</decor></application>\n<application class="Horizon-client" title="Omnissa Horizon Client"><maximized>no</maximized><decor>yes</decor></application>\n</applications>|' /etc/xdg/openbox/rc.xml \
    && grep -q 'class="Horizon-client"' /etc/xdg/openbox/rc.xml

# Use systemd as command
CMD [ "/usr/sbin/init" ]

## Build
# git clone https://github.com/Overmorrow1501/horizon-client-toolbox.git
# cd horizon-client-toolbox && podman build -t horizon-client-toolbox .
## Run using distrobox - If user wants to run Openforti, which requires pppd, rootfull container must be used
# distrobox create --unshare-netns --root  --init --image localhost/horizon-client-toolbox  --name XXXXX
# Don't use --unshare-ipc: the host X server must see the client's MIT-SHM segments (else BadShmSeg and the session closes)
# distrobox create --root --unshare-netns --unshare-process   --init --image localhost/horizon-client-toolbox  --name XXXXX
