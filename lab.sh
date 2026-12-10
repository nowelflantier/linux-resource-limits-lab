#!/usr/bin/env bash
set -euo pipefail
test "$RUNNER_ENVIRONMENT" = github-hosted
test "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs
units=(lab-job-a lab-job-b)
cleanup() {
  sudo systemctl stop "${units[@]}" 2>/dev/null || true
  sudo ip netns del labprobe 2>/dev/null || true
  if [[ -n ${pcpid:-} ]]; then kill "$pcpid" 2>/dev/null || true; fi
}
trap cleanup EXIT
export PAPERCLIP_HOME="$RUNNER_TEMP/pc"
echo "Installing fixed Paperclip release"
timeout 120 npm install --prefix "$RUNNER_TEMP/pc-install" --no-audit --no-fund --fetch-retries=1 paperclipai@2026.1207.0
echo "Starting Paperclip via onboarding"
"$RUNNER_TEMP/pc-install/node_modules/.bin/paperclipai" onboard --yes </dev/null > "$RUNNER_TEMP/pc.log" 2>&1 &
pcpid=$!
if ! timeout 100 bash -c 'until curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:3100/api/health >/dev/null 2>&1; do sleep 2; done'; then tail -30 "$RUNNER_TEMP/pc.log"; exit 1; fi
cat > "$RUNNER_TEMP/probe-services.sh" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:3100/api/health >/dev/null
PGPASSWORD=paperclip PGCONNECT_TIMEOUT=2 psql -w -h 127.0.0.1 -p 54329 -U paperclip -d paperclip -Atqc 'select count(*) from companies' >/dev/null
PROBE
chmod 700 "$RUNNER_TEMP/probe-services.sh"
"$RUNNER_TEMP/probe-services.sh"
sudo systemctl start ssh
ssh-keygen -q -t ed25519 -N '' -f "$RUNNER_TEMP/probe-key"
mkdir -p ~/.ssh
chmod 700 ~/.ssh
cat "$RUNNER_TEMP/probe-key.pub" >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
sudo ip netns add labprobe
sudo ip link add labhost type veth peer name labpeer
sudo ip link set labpeer netns labprobe
sudo ip addr add 192.0.2.1/30 dev labhost
sudo ip link set labhost up
sudo ip -n labprobe addr add 192.0.2.2/30 dev labpeer
sudo ip -n labprobe link set labpeer up
sudo ip -n labprobe link set lo up
sudo ip netns exec labprobe ssh-keyscan -T 2 192.0.2.1 > "$RUNNER_TEMP/known_hosts"
probe() {
  local start=$SECONDS
  if ! sudo ip netns exec labprobe timeout 3 ssh -v -o IPQoS=none -o IdentitiesOnly=yes -i "$RUNNER_TEMP/probe-key" -o BatchMode=yes -o UserKnownHostsFile="$RUNNER_TEMP/known_hosts" -o StrictHostKeyChecking=yes "$USER@192.0.2.1" "$RUNNER_TEMP/probe-services.sh"; then
    echo "::error::Availability probe failed"
    sudo journalctl -u ssh -n 15 --no-pager || true
    sudo systemctl stop "${units[@]}" || true
    return 1
  fi
  echo "SSH + Paperclip database probe passed at $(date -u +%T), elapsed < $((SECONDS-start+1))s"
}
probe
db="$RUNNER_TEMP/jobs.sqlite"
python3 - "$db" <<'PY'
import sqlite3,sys
with sqlite3.connect(sys.argv[1]) as c:
    c.executescript("create table jobs(id text primary key, state text); create table effects(id text primary key); insert into jobs values ('a','active'), ('b','queued');")
PY
cat > "$RUNNER_TEMP/job.py" <<'PY'
import sqlite3,sys
db, job, mode = sys.argv[1:]
with sqlite3.connect(db) as c:
    c.execute("insert or ignore into effects values (?)", (job,))
    if mode == "finish":
        c.execute("update jobs set state='done' where id=?", (job,))
if mode == "hold":
    while True:
        pass
PY
sudo systemd-run --unit=lab-job-a -p CPUQuota=25% -p MemoryMax=64M -p RuntimeMaxSec=35s -p TimeoutStopSec=2s -p KillMode=control-group /usr/bin/python3 "$RUNNER_TEMP/job.py" "$db" a hold
sleep 1
python3 - "$db" <<'PY'
import sqlite3,sys
with sqlite3.connect(sys.argv[1]) as c:
    assert c.execute("select * from jobs order by id").fetchall()==[('a','active'),('b','queued')]
    assert c.execute("select * from effects").fetchall()==[('a',)]
PY
for i in 1 2; do probe; sleep 15; done
timeout 15 bash -c 'until test "$(systemctl show -p Result --value lab-job-a.service)" = timeout; do sleep 1; done'
probe
sudo python3 "$RUNNER_TEMP/job.py" "$db" a finish
sudo python3 "$RUNNER_TEMP/job.py" "$db" b finish
python3 - "$db" <<'PY'
import sqlite3,sys
with sqlite3.connect(sys.argv[1]) as c:
    assert c.execute("select * from jobs order by id").fetchall()==[('a','done'),('b','done')]
    assert c.execute("select * from effects order by id").fetchall()==[('a',),('b',)]
print("Fixture: one queued job and exactly one durable effect per job after replay")
PY
probe
