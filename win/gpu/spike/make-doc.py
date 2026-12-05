"""Builds the spike's HCS document from a running workspace's hcs.json.

  make-doc.py <workspace hcs.json> <outdir> [extra cmdline...]
Env: FIOV (hosting model or 'none'), KERNEL (file in outdir, default vmlinuz),
     NOINITRD=1, CMDLINE (replaces the whole command line).
"""
import json, os, sys

src, outdir = sys.argv[1], sys.argv[2]
d = json.load(open(src))
vm = d['VirtualMachine']
k = vm['Chipset']['LinuxKernelDirect']
k['KernelFilePath'] = outdir + '\\' + os.environ.get('KERNEL', 'vmlinuz')
if os.environ.get('NOINITRD'):
    k.pop('InitRdPath', None)
else:
    k['InitRdPath'] = outdir + '\\initrd-hyperv.img'
k['KernelCmdLine'] = os.environ.get('CMDLINE') or (
    k['KernelCmdLine'].replace(' quiet', '').replace('bromure.p9=bromure-meta,bromure-outbox', ''))
k['KernelCmdLine'] += ' ' + ' '.join(sys.argv[3:])
dev = vm['Devices']
dev.pop('Plan9', None)
dev['ComPorts'] = {'0': {'NamedPipe': '\\\\.\\pipe\\hdvspike-com1'}}
dev['Scsi'] = {'0': {'Attachments': {'0': {'Type': 'VirtualDisk', 'Path': outdir + '\\disk.vhdx'}}}}
v = os.environ.get('FIOV', 'External')
if v != 'none':
    dev['FlexibleIov'] = {'11111111-2222-3333-4444-555555555555': {
        'EmulatorId': '6f5a2b1e-3c4d-4e5f-8a9b-0c1d2e3f4a5b', 'HostingModel': v}}
d['Owner'] = 'hdv-spike'
json.dump(d, open(outdir + '\\hcs.json', 'w'), indent=1)
print(k['KernelCmdLine'])
