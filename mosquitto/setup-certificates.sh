#!/bin/bash

set -euxo pipefail

SERVERNAME="reborn_cloud-mqtt-broker"

make-cadir certs
cd certs

CA_PASSWORD="$(openssl rand 32 | hexdump -e'4/4 "%08X"')"
MOSQUITTO_CERT_PASSWORD="$(openssl rand 32 | hexdump -e'4/4 "%08X"')"

printf "$CA_PASSWORD" > ca_passfile

./easyrsa init-pki
printf "$CA_PASSWORD\n$CA_PASSWORD\nREBORN CA\n" | ./easyrsa build-ca
./easyrsa "--passout=pass:$MOSQUITTO_CERT_PASSWORD" "--passin=file:ca_passfile" build-server-full "$SERVERNAME"

cp pki/ca.crt ../ca.pem
cp "pki/issued/$SERVERNAME.crt" ../cert.pem
openssl pkey -in pki/private/$SERVERNAME.key -out ../key.pem --passin "pass:$MOSQUITTO_CERT_PASSWORD"