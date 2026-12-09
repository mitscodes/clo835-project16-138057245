# Runbook: Project 16, student 138057245

All commands are copy-paste. Run them from the repository root on the host that runs the cluster.
Variables used everywhere:

```bash
export ID=138057245
export NS=orch-$ID
export MAIN=http://localhost:8080          # kind: NodePort 30080 -> host 8080
alias k='kubectl --context kind-orch-$ID'
# AWS kubeadm presentation (run on the master, deployed with bootstrap-aws.sh):
# export MAIN=http://localhost:30080; alias k=kubectl
```

Before the demo: `./bootstrap.sh` (kind) or `./bootstrap-aws.sh` (AWS master) has finished and `k -n $NS get deploy worker-$ID` shows 0 replicas.
Use three terminals: **T1** commands, **T2** the latency probe, **T3** `watch`/`-w` output.

---

## 0. Show the system and the client (demo steps 1 to 3)

```bash
git log -1 --format='%H %ad %s'
k -n $NS get all,scaledobject,sa,role,rolebinding
```
Point out: `138057245` in every name, and `deployment.apps/worker-138057245   0/0`.

```bash
curl -s $MAIN/ping                         # quick request, answered immediately
k -n $NS get pods                          # main, orchestrator, redis: 1/1 Ready
```

**T2**, start the probe and leave it on screen for the rest of the demo:
```bash
./scripts/probe.sh evidence/probe-demo.log
```

---

## 1. Burst of N queue jobs: KEDA 0 -> cap -> 0

Predict first (say it out loud): *"N jobs, one replica per waiting job, so KEDA asks for min(N, 10); the quota may stop it lower."*

**T3**
```bash
watch -n 2 "kubectl -n $NS get scaledobject,hpa,pods"
```
**T1**
```bash
./scripts/burst.sh 24 30                   # 24 jobs, 30 s each, through the Main Server
k -n $NS get scaledobject,hpa              # TARGETS, REPLICAS grow
curl -s $MAIN/queueStats                   # wait / active / completed counters
```
Expected: replicas climb 0 -> 1 -> ... -> cap (8 with the default quota), jobs finish, the queue empties, about 30 to 60 s later replicas fall back to 0.
Confirm the end state: `k -n $NS get deploy worker-$ID` shows `0/0`.

Each job's record carries the ID: `curl -s $MAIN/queueStats`, and for one job
`k -n $NS exec deploy/orchestrator-$ID -- wget -qO- http://localhost:8080/jobs/1`
(result contains `"studentId":"138057245"` and the worker Pod name).

---

## 2. One ephemeral job created through the API

Predict: *"The orchestrator POSTs a Job to the API server with its own ServiceAccount token. A Job and a Pod labelled student-id=138057245 appear, run N seconds, and complete."*

**T3**
```bash
watch -n 2 "kubectl -n $NS get jobs,pods -l app=ephemeral-worker"
```
**T1**
```bash
./scripts/ephemeral.sh 60
k -n $NS logs -l app=ephemeral-worker --tail=5           # JSON lines with "studentId":"138057245"
k -n $NS logs deploy/orchestrator-$ID --tail=3           # "job_created" line from the orchestrator
k -n $NS get jobs -l student-id=$ID --show-labels
```
Expected: `ephemeral-138057245-<hex>` Job `0/1` -> `1/1`, Pod `Running` -> `Completed`. The probe keeps ticking.
Proof that it was the orchestrator, not me: `k -n $NS get job -l app=ephemeral-worker -o jsonpath='{.items[0].metadata.labels.created-by}'` prints `orchestrator`, and the orchestrator log has the `job_created` event.

---

## 3. Main Server stays responsive

Evidence is the probe (T2) running during sections 1 and 2.
```bash
cat evidence/probe-demo.log | tail -40
# summary of the demo log:
sed -n 's/.*latency_ms=\([0-9.]*\).*/\1/p' evidence/probe-demo.log | sort -n | awk '{v[NR]=$1} END{printf "n=%d min=%.1f p50=%.1f max=%.1f ms\n", NR, v[1], v[int(NR*0.5)+1], v[NR]}'
grep -c SPIKE evidence/probe-demo.log
```
Expected: latency of a few ms, flat; the number of SPIKE lines is 0, while jobs run for 30 to 60 s.
Why: `POST /work` only forwards to the orchestrator, which does a Redis `addBulk` or one API call (milliseconds) and returns a job id. The long task runs in a worker/Job Pod.

Fully automatic version that writes everything into `evidence/`:
```bash
./scripts/run-evidence.sh                  # about 4 to 6 minutes
```

---

## 4. Kill a worker mid-drain: the job is not lost

Predict: *"The killed worker's job stays in BullMQ's `active` list with a lock that expires after about 15 s. Another worker's stalled-job check (every 10 s) moves it back to `wait`; it is processed again; nothing is lost."*

```bash
./scripts/burst.sh 12 40
k -n $NS get pods -l app=worker -w         # in T3, wait until 3 or more Pods run
```
```bash
VICTIM=$(k -n $NS get pods -l app=worker -o jsonpath='{.items[0].metadata.name}')
k -n $NS logs $VICTIM --tail=3             # shows "start" of a job
k -n $NS delete pod $VICTIM --grace-period=0 --force       # simulates a crash (OOM kill, node loss)
```
Watch the recovery:
```bash
k -n $NS logs -l app=worker --tail=50 --prefix | grep -E 'stalled_detected|"start"' | tail
curl -s $MAIN/queueStats                   # wait+active shrink to 0; failed stays 0
```
Expected: a `stalled_detected` log line in a surviving worker about 15 to 25 s after the kill, then a `start` for the same `jobId`; at the end `completed` equals the number posted and `failed` is 0.
A plain `k -n $NS delete pod $VICTIM` (graceful) also loses nothing: the worker stops taking jobs and has 25 s to finish the current one; a longer job is recovered the same way.

How it is safe (say this): Redis holds the job in the `active` list until a worker acknowledges it; the worker keeps a renewable lock (`lockDuration` 15 s); a dead worker stops renewing, the lock expires, a live worker's stalled check moves the job back to `wait` (up to `maxStalledCount` 3 times); `attempts: 3` retries jobs that throw. KEDA's second trigger watches the `active` list, so a replica stays alive while a crashed worker's job still sits there.

---

## 5. RBAC: can create Jobs here, nothing elsewhere

```bash
k -n $NS get sa,role,rolebinding -o wide
k -n $NS get role orchestrator-$ID -o yaml | sed -n '/^rules:/,$p'
SA=system:serviceaccount:$NS:orchestrator-$ID
k auth can-i create jobs -n $NS --as=$SA            # yes
k auth can-i get pods    -n $NS --as=$SA            # yes
k auth can-i delete jobs -n $NS --as=$SA            # no  (no delete verb)
k auth can-i create pods -n $NS --as=$SA            # no
k auth can-i get secrets -n $NS --as=$SA            # no
k auth can-i create jobs -n default --as=$SA        # no  (other namespace)
k auth can-i create jobs -n kube-system --as=$SA    # no
k auth can-i list nodes --as=$SA                    # no  (cluster-wide)
```
The same question from inside the orchestrator Pod, with its real token:
```bash
for n in $NS default kube-system; do
  k -n $NS exec deploy/orchestrator-$ID -- wget -qO- http://localhost:8080/selfTest/$n; echo
done
```
Expected: `allowed:true` for `orch-138057245`, `allowed:false` with `jobs.batch is forbidden` for the others.
`k get clusterrolebinding -o json | grep -c orchestrator-138057245` prints 0: there is no cluster-wide binding.

---

## 6. Twist helper: quota and burst chosen by the instructor

Prediction arithmetic (write it down before applying anything). Fixed Pods that always count: main 50m + orchestrator 50m + redis 50m = **150m**, and 3 pods; the running ephemeral Job counts **50m**, 1 pod; each worker requests **100m** CPU, **64Mi** memory.
```
by CPU    : floor( (requests.cpu - 150m - 50m) / 100m )
by pods   : pods - 3 - 1
by memory : floor( (requests.memory - 3*64Mi - 16Mi) / 64Mi )
ceiling   = min( maxReplicaCount 10 , by CPU , by pods , by memory , burst size N )
```
Default quota (requests.cpu 1, pods 20, memory 1Gi): CPU gives floor(800/100) = 8, pods 16, memory 12, so the ceiling is **8**.
Example: instructor says requests.cpu = 700m, N = 20: floor(500/100) = 5, so KEDA wants 10 but stops at **5**.

Apply the bound and post the burst:
```bash
k -n $NS patch resourcequota quota-$ID --type merge -p '{"spec":{"hard":{"requests.cpu":"700m"}}}'
# or a pod cap:  -p '{"spec":{"hard":{"pods":"8"}}}'
./scripts/ephemeral.sh 120                 # keeps one ephemeral Pod running while the burst runs
./scripts/burst.sh 20 40
watch -n 2 "kubectl -n $NS get scaledobject,hpa,pods"
```
When it stalls, prove why:
```bash
k -n $NS get rs -l app=worker
k -n $NS describe rs -l app=worker | tail -15           # "exceeded quota: quota-138057245 ... requested: requests.cpu=100m, used: ..., limited: ..."
k -n $NS get events --field-selector reason=FailedCreate
k -n $NS describe resourcequota quota-$ID               # Used vs Hard
```
Jobs that arrive once the ceiling is hit are not rejected: they wait in the Redis `wait` list and are picked up as running workers finish.
Reset the quota afterwards: `k apply -f manifests/01-resourcequota.yaml`.

---

## 7. Events timeline (demo step 8)
```bash
k -n $NS get events --sort-by=.lastTimestamp | grep -E 'SuccessfulRescale|KEDAScaleTarget|Killing|FailedCreate|ScaledObject|Scaled' | tail -30
```
Walk it in order: scale up (`SuccessfulRescale`), the Pod kill (`Killing`/forced delete), replacement, scale down to zero.

---

## 8. Tear everything down and prove nothing is left
```bash
./teardown.sh
```
It deletes the ScaledObject first, then the namespace (which removes Jobs, Pods, Redis, RBAC, quota), then prints leftovers (expect `none`) and that the namespace is gone.
Verify by hand:
```bash
k get jobs,pods,scaledobjects -A | grep 138057245 || echo "nothing left"
k get ns orch-138057245
```
To remove the whole cluster as well: `./teardown.sh --cluster`.
