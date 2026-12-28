#!/bin/bash
set -euo pipefail
umask 077
if [[ $# != 1 ]]; then
    printf '%s\n' "Usage: $0 NEW_TLS_DIRECTORY" >&2
    exit 64
fi
mkdir -m 700 -- "$1"
cd -- "$1"

cat > ca.cnf <<'EOF'
[req]
prompt = no
distinguished_name = ca_name
x509_extensions = ca_extensions
[ca_name]
CN = Fusion Morning Brief Loopback Test CA
[ca_extensions]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

cat > server.cnf <<'EOF'
[req]
prompt = no
distinguished_name = server_name
[server_name]
CN = Fusion Morning Brief Loopback Stub
[server_extensions]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF

/usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out ca.key
/usr/bin/openssl req -new -x509 -days 2 -sha256 -config ca.cnf -key ca.key -out ca.pem
/usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out server.key
/usr/bin/openssl req -new -sha256 -config server.cnf -key server.key -out server.csr
/usr/bin/openssl x509 -req -days 1 -sha256 -extfile server.cnf -extensions server_extensions \
    -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.pem
/usr/bin/openssl x509 -in ca.pem -outform DER -out ca.der
/usr/bin/openssl verify -purpose sslserver -CAfile ca.pem server.pem
