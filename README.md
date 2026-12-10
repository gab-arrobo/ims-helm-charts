<!--
Copyright (C) 2026 Intel Corporation

SPDX-License-Identifier: Apache-2.0
-->

# ims-helm-charts

Helm chart that deploys the Aether IMS (VoNR) in the Kubernetes cluster that runs the
Aether SD-Core. It is the Kubernetes form of `aether-docker-components/ims`
(`sa-vonr-ims-deploy.yaml`) and runs the same images.

| Chart | Components |
|---|---|
| `ims` | DNS, MySQL, PyHSS, I-CSCF, S-CSCF, SMSC, P-CSCF, RTPengine |

The N5 proxy that the Docker Compose deployment had is gone: the P-CSCF calls the AF of the SD-Core
(`5g-control-plane`, `config.af`) at `af.<sd-core namespace>.svc.cluster.local:7782`, in the same cluster.

## Versioning

The chart's version is taken from the `VERSION` file when it is published; the `version` field in
`ims/Chart.yaml` stays at `0.0.0` and is not edited in pull requests.

Only releases are published. A merge to `main` that sets `VERSION` to a release, for example `0.0.2`,
tags `v0.0.2` and publishes the chart as `0.0.2`; the version then moves on to `0.0.3-dev`. Merges with
`VERSION` at a `-dev` version publish nothing.

If publishing fails, re-run the failed workflow run: a release whose tag already points to that commit
is kept as is, and charts already in the registry are skipped.

## Install

```
helm install ims ./ims -n ims --create-namespace \
  --set pcscfIp=<node address> \
  --set dns.clusterIP=<free address of the Service CIDR>
```

| Value | Meaning |
|---|---|
| `pcscfIp` (required) | Address of the node that runs the P-CSCF and RTPengine. The UEs reach them there, through the UPF. Give the same address to the SMF as `pcscfInfos.ipv4`. |
| `dns.clusterIP` (required) | Fixed address of the IMS DNS Service, a free one of the cluster's Service CIDR (the chart does not choose it, see below). |
| `mcc`, `mnc` | PLMN of the IMS domain `ims.mnc<MNC>.mcc<MCC>.3gppnetwork.org`. |
| `af.host`, `af.port` | Where the P-CSCF finds the AF. Default `af.aether-5gc.svc.cluster.local:7782`. |
| `nodeSelector`, `hostNodeSelector` | Pin the pods; `hostNodeSelector` is for the P-CSCF and RTPengine, which have to be on the node of `pcscfIp`. |
| `securityContext`, `<component>.securityContext` | `securityContext` of every container, init containers included; the one of a component (`mysql`, `pyhss`, `icscf`, `provisioning`, ...) is merged over it, and what the chart needs (`privileged`, with `allowPrivilegeEscalation: true`, and `NET_ADMIN`, added to the capabilities given) over both. See below. |

See `ims/values.yaml` for the rest.

The namespace must allow privileged pods (`pod-security.kubernetes.io/enforce: privileged`): RTPengine runs
privileged, as it does in the Compose file (and the P-CSCF too, with `pcscf.nonlocalBind`).

On some nodes (seen on Ubuntu 26.04 with containerd 2.3) the container runtime's AppArmor profile keeps a
container from signalling its own processes. MySQL then never starts ("pkill: killing pid ... failed:
Permission denied", then "A mysqld process already exists"), and with it PyHSS, the CSCFs and the SMSC.
Run the containers unconfined by AppArmor there:

```
--set securityContext.appArmorProfile.type=Unconfined
```

## How it differs from Docker Compose

- **Configuration:** the files of `aether-docker-components/ims/<component>` are in `ims/files/<component>` and
  are mounted from ConfigMaps at the same `/mnt/<component>`, where the images' init scripts expect them. The
  init scripts and configuration are unchanged, except that the DNS forwarder is `FORWARDER_IP` instead of
  `8.8.8.8` (`files/dns/named.conf` and one `sed` line in `files/dns/dns_init.sh`), and that
  `files/rtpengine/rtpengine_init.sh` takes `LISTEN_CLI` from the environment when it is set, and
  `files/pcscf/pcscf_init.sh` sets `ip_nonlocal_bind` only when `NONLOCAL_BIND=true` and copies `route/` and
  `sems/` with `cp -rL` (in a ConfigMap volume a directory is a symlink, which `cp -r` copies as a dangling link). The copies have to follow
  changes of the originals.
- **Addresses:** the fixed `172.22.0.0/24` addresses are gone. A component binds its pod address
  (`$(POD_IP)`); the IMS zone answers with the address of its Service. The DNS pod looks those up when it starts.
- **Name resolution:** every IMS pod uses the IMS DNS as its only resolver. It serves the IMS zones and
  forwards the rest (`mysql`, the AF) to the cluster DNS. A pod's DNS settings are fixed when it is rendered,
  which is why the DNS Service has a fixed `dns.clusterIP`.
- **P-CSCF and RTPengine** use the node's network (`hostNetwork`) at `pcscfIp`, as in Compose. They must run on
  the same node. The P-CSCF no longer sets the node's `ip_nonlocal_bind` sysctl (Compose did, always), nor runs
  privileged, unless `pcscf.nonlocalBind` is set: it binds `pcscfIp`, an address of the node. RTPengine still runs
  privileged, which only kernel forwarding needs. Nothing else is exposed outside the cluster.
- **MySQL** keeps its data on a PersistentVolumeClaim (`mysql.persistence`); PyHSS keeps the subscribers there.
- **Not carried over:** the SCTP Diameter transport (`expose` of `/sctp` in Compose); Services here are TCP/UDP.

## Status

Verified: `helm lint`, `helm template`, and `kubectl apply --dry-run=server` against an RKE2 cluster accept the
rendered objects, the DNS substitutions of `files/dns/dns_init.sh` produce the expected zones, and the
provisioning script passes its tests against a fake PyHSS (not the real one: the payloads follow the README and
the PyHSS 1.0.2 source).

Deployed by the [Aether OnRamp](https://github.com/opennetworkinglab/aether-onramp) IMS blueprint on a
single-node cluster, the chart has also been tested end to end: the pods start (MySQL on a fresh volume), PyHSS is
provisioned, and VoNR calls succeed between two pairs of phones, which exercises the IMS DNS, SIP between the
components through Service addresses, and RTPengine. **Not verified:** the P-CSCF and RTPengine on a node other
than the one the UPF routes through (`hostNodeSelector` on a multi-node cluster).

## Provisioning the subscribers

With `provisioning.enabled` a Job (a Helm hook, run after every install and upgrade) provisions PyHSS through
its REST API from IMSI ranges, as simapp provisions the SD-Core:

```yaml
provisioning:
  enabled: true
  subscribers:
    - imsiStart: "001010100007500"    # quote the digits: they would be read as numbers
      imsiEnd:   "001010100007899"
      msisdnStart: "9000000000"       # the MSISDN of each IMSI follows the IMSI one by one
      key: "5122250214c33e723a5dd523fc145fc0"
      opc: "981d464c7c52eb6e5036234984ad0bcf"
```

Use the same IMSIs and keys as simapp. For each IMSI it creates the AUC, the subscriber and the IMS subscriber
(and the `internet` and `ims` APNs once), as in the manual steps of `aether-docker-components/ims/README.md`.
It can be run again: what exists is kept (a changed key is **not** updated), what is missing is created.

- `provisioning.provisioningKey` is only needed when PyHSS runs with `lock_provisioning`, which its shipped
  configuration does not.
- The SQN of the AUC starts at `sqn` (default 0). The core and the IMS each keep their own SQN of a SIM; a SIM
  that finds one behind the other resynchronises.
- Without `provisioning.enabled`, use the API by hand: Service `pyhss`, port 8080 (`pyhss.api.serviceType:
  NodePort` to reach it from outside the cluster).

`python3 -m unittest discover tests` runs the script against a fake PyHSS.
