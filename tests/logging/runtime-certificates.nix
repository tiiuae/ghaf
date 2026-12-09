# SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
# SPDX-License-Identifier: Apache-2.0
{
  runCommand,
  openssl,
  curl,
  python3,
  systemd,
  ghaf-journal-remote,
}:
runCommand "journal-runtime-certificates"
  {
    nativeBuildInputs = [
      openssl
      curl
      python3
      systemd
      ghaf-journal-remote
    ];
  }
  ''
    issue() {
      local id=$1 cn=$2 constraint=$3 usage=digitalSignature
      if [[ $constraint == CA:TRUE* ]]; then usage=keyCertSign; fi
      shift 3
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
        -subj "/CN=$cn" -addext "basicConstraints=critical,$constraint" -addext "keyUsage=critical,$usage" \
        -keyout "$id.key" -out "$id.pem" "$@"
    }
    issue static-ca static-ca CA:TRUE
    issue runtime-ca runtime-ca CA:TRUE
    issue server localhost CA:FALSE -CA static-ca.pem -CAkey static-ca.key -addext subjectAltName=IP:127.0.0.1
    issue static net-vm CA:FALSE -CA static-ca.pem -CAkey static-ca.key
    slot=rtapp-1-vm
    for generation in first second; do
      issue "$generation-issuer" "$generation-issuer" CA:TRUE,pathlen:0 -CA runtime-ca.pem -CAkey runtime-ca.key
      issue "$generation" "$slot" CA:FALSE -CA "$generation-issuer.pem" -CAkey "$generation-issuer.key"
      openssl x509 -in "$generation.pem" -outform DER -out "$generation.der"
      cat "$generation-issuer.pem" >> "$generation.pem"
    done
    cat static-ca.pem runtime-ca.pem > trust.pem
    cp first.der active.der
    systemd-journal-remote --listen-https=127.0.0.1:23456 --split-mode=none \
      --output="$PWD/remote.journal" --key="$PWD/server.key" --cert="$PWD/server.pem" --trust="$PWD/trust.pem" \
      --authenticated-source=net-vm --authenticated-source="$slot:$PWD/active.der" &
    receiver=$!
    trap 'kill "$receiver" 2>/dev/null || true' EXIT

    upload() {
      local cert=$1 message=$2
      printf '__REALTIME_TIMESTAMP=%s\n__MONOTONIC_TIMESTAMP=1\n_BOOT_ID=67a209039a5b4ce4a742039e6fd35aaa\nMESSAGE=%s\n\n' \
        "$(date +%s%6N)" "$message" > entry
      curl --silent --show-error --retry-connrefused --retry 3 --max-time 5 \
        --cacert static-ca.pem --cert "$cert.pem" --key "$cert.key" \
        --header 'Content-Type: application/vnd.fdo.journal' --data-binary @entry \
        --output /dev/null --write-out '%{http_code}' https://127.0.0.1:23456/upload
    }
    test "$(upload static regular)" = 202
    test "$(upload first original)" = 202
    # journal-upload uses a long-lived POST. Revoke a leaf after one entry has
    # reached the journal and confirm the same stream cannot append a second.
    python3 - <<'PY'
    import http.client
    import pathlib
    import ssl
    import subprocess
    import time

    tls = ssl.create_default_context(cafile="static-ca.pem")
    tls.load_cert_chain("first.pem", "first.key")
    client = http.client.HTTPSConnection("127.0.0.1", 23456, context=tls, timeout=5)
    client.putrequest("POST", "/upload")
    client.putheader("Content-Type", "application/vnd.fdo.journal")
    client.putheader("Transfer-Encoding", "chunked")
    client.endheaders()

    def chunk(message):
        body = pathlib.Path("entry").read_bytes().replace(b"MESSAGE=original", b"MESSAGE=" + message)
        client.send(f"{len(body):x}\r\n".encode() + body + b"\r\n")

    chunk(b"stream")
    for _ in range(100):
        messages = subprocess.check_output(["journalctl", "--quiet", "--file=remote.journal",
                                            "-o", "cat", "_GHAF_SOURCE=rtapp-1-vm"])
        if b"stream" in messages.splitlines():
            break
        time.sleep(0.05)
    else:
        raise RuntimeError("The live stream did not reach the journal")

    pathlib.Path("active.der").unlink()
    try:
        chunk(b"retired-stream")
        client.send(b"0\r\n\r\n")
        assert client.getresponse().status >= 400
    except ConnectionError:
        pass
    client.close()
    PY
    test "$(upload first deleted)" = 403
    cp second.der active.der
    test "$(upload first retired)" = 403
    test "$(upload second replacement)" = 202
    test "$(journalctl --quiet --file=remote.journal -o cat _GHAF_SOURCE=net-vm)" = regular
    test "$(journalctl --quiet --file=remote.journal -o cat "_GHAF_SOURCE=$slot")" = "$(printf 'original\nstream\nreplacement')"
    touch "$out"
  ''
