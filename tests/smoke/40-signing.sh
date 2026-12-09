signing_clients=$(bash signing/clients.sh) || { echo "FAIL  signing client setup"; exit 1; }
"$signing_clients/venv/bin/python" signing/e2e.py "$signing_clients" || fail=1
