# gpu-switch

A Proxmox hookscript for VMs that **take turns on the same passed-through GPUs**: one main VM normally holds them (e.g. a local-LLM VM), spare VMs borrow them now and then (a gaming VM, a test copy of the main VM).

- **Start a spare** and the main VM shuts down first. If it hasn't shut down within the timeout, it's stopped. The spare starts once the GPUs are free.
- **Stop the spare** (from Proxmox, or shut it down from inside) and the main VM starts again, but only if it was running before, and not while the host itself is shutting down.
- **Refused:** a second spare while one runs, and the main VM while a spare holds the GPUs (Proxmox would fail on the busy GPUs anyway; this says why).
- **Monitoring:** while the main VM is parked, `gpu_switch_parked{vmid,name,spare} 1` is written for the node exporter's textfile collector (`/var/lib/node-textfile`, if it exists). `HostNotReporting` ignores the parked VM, and keeps ignoring it for 10 minutes after, while it starts again.

## Install

On the Proxmox host, as root (the VM ids are yours):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/rahulsrma26/homelab/refs/heads/main/scripts/gpu-switch/install.sh) \
    --main 1064 --spares "2064 1072"
```

It:
- adds the content type `snippets` to the storage if it lacks it (`--storage`, default `local`);
- copies the hookscript there (`gpu-switch.sh`) and writes `/etc/gpu-switch.conf`;
- sets the hookscript on the main VM and each spare.

`--timeout 180` is the main VM's shutdown limit in seconds. `--dry-run` shows what would change.

Re-running it with a new list replaces the old one, and takes the hookscript off VMs no longer listed. It never replaces another hookscript a VM already has: it stops and says which.

```bash
install.sh --remove      # the hookscript off every VM that has it, then its files
journalctl -t gpu-switch # what it did
```

## Notes

- The spares should have `onboot 0`, the main VM `onboot 1`.
- A spare's own shutdown from inside the guest counts as a stop: the main VM comes back.
- To keep the main VM off after a spare, stop the main VM by hand *before* starting the spare. It's only started again if it was running when the spare started.
