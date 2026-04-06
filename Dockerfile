## Good Old stable release
FROM oraclelinux:9 
LABEL maintainer="moro"
LABEL version="0.0.1"
# Update this URL as necessary
ENV URL="https://download3.omnissa.com/software/CART26FQ4_LIN64_RPMPKG_2512.1/Omnissa-Horizon-Client-2512-8.17.1-22261155021.x64.rpm"


RUN dnf update -y && \
    dnf install -y oracle-epel-release-el9.x86_64  && \
    dnf install -y systemd sudo libxkbfile \
        atk at-spi2-atk gtk3 cairo gdk-pixbuf2 \
        libsecret usbutils opensc pcsc-lite \
        ccid openssl-libs openfortivpn wireguard-tools bash-completion openssh-clients && \
    dnf remove -y openssh-server && \
    dnf install -y $URL \
    && dnf clean all && rm -rf /var/cache/dnf

## https://wiki.archlinux.org/title/Common_Access_Card 
RUN mkdir -p /usr/lib/omnissa/horizon/pkcs11/ \
    && ln -s /usr/lib64/pkcs11/opensc-pkcs11.so /usr/lib/omnissa/horizon/pkcs11/libopenscpkcs11.so \
    && ln -sf /usr/lib64/libcrypto.so.3 /usr/lib/omnissa/libcrypto.so.3 \
    && ln -sf /usr/lib64/libssl.so.3 /usr/lib/omnissa/libssl.so.3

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

# Use systemd as command
CMD [ "/usr/sbin/init" ]

## Build
# git clone https://github.com/Overmorrow1501/horizon-client-toolbox.git
# cd horizon-client-toolbox && podman build -t horizon-client-toolbox .
## Run using distrobox - If user wants to run Openforti, which requires pppd, rootfull container must be used
# distrobox create --unshare-netns --root  --init --image localhost/horizon-client-toolbox  --name XXXXX
# distrobox create --root --unshare-netns --unshare-ipc --unshare-process   --init --image localhost/horizon-client-toolbox  --name XXXXX


