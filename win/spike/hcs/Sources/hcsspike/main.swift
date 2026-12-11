import CHcs
import WinSDK
import Foundation

func wstr(_ s: String) -> [WCHAR] { Array(s.utf16) + [0] }
func guid(_ s: String) -> GUID { var g = GUID(); _ = wstr("{\(s)}").withUnsafeBufferPointer { CLSIDFromString($0.baseAddress, &g) }; return g }
func portGUID(_ p: UInt32) -> GUID { guid(String(format: "%08X-FACB-11E6-BD58-64006A7986D3", p)) }

func waitOp(_ what: String, _ body: (HCS_OPERATION) -> HRESULT) -> String? {
  let op = HcsCreateOperation(nil, nil)!
  defer { HcsCloseOperation(op) }
  let hr = body(op)
  guard hr >= 0 else { print("\(what): call hr=0x\(String(UInt32(bitPattern: hr), radix: 16))"); return nil }
  var res: PWSTR? = nil
  let hr2 = HcsWaitForOperationResult(op, INFINITE, &res)
  let s = res.map { String(decodingCString: $0, as: UTF16.self) } ?? ""
  if let res { LocalFree(res) }
  if hr2 < 0 { print("\(what): result hr=0x\(String(UInt32(bitPattern: hr2), radix: 16)) \(s)"); return nil }
  return s
}

let tools = #"C:\Program Files\WSL\tools\"#
let initrd = CommandLine.arguments[1]
let id = "bromure-spike-\(GetCurrentProcessId())"
let pipe = #"\\.\pipe\"# + id + "-com1"
let config = """
{"Owner":"bromure","SchemaVersion":{"Major":2,"Minor":3},"ShouldTerminateOnLastHandleClosed":true,
 "VirtualMachine":{"StopOnReset":true,
  "Chipset":{"UseUtc":true,"LinuxKernelDirect":{"KernelFilePath":"\(tools.replacingOccurrences(of: "\\", with: "\\\\"))kernel","InitRdPath":"\(initrd.replacingOccurrences(of: "\\", with: "\\\\"))","KernelCmdLine":"console=ttyS0 earlycon=uart8250,io,0x3f8,115200 panic=-1 quiet"}},
  "ComputeTopology":{"Memory":{"SizeInMB":512,"AllowOvercommit":true},"Processor":{"Count":2}},
  "Devices":{"ComPorts":{"0":{"NamedPipe":"\(pipe.replacingOccurrences(of: "\\", with: "\\\\"))"}},
   "HvSocket":{"HvSocketConfig":{"DefaultBindSecurityDescriptor":"D:P(A;;FA;;;WD)","DefaultConnectSecurityDescriptor":"D:P(A;;FA;;;WD)"}}}}}
"""
var system: HCS_SYSTEM? = nil
let t0 = Date()
guard waitOp("create", { op in wstr(id).withUnsafeBufferPointer { i in wstr(config).withUnsafeBufferPointer { c in HcsCreateComputeSystem(i.baseAddress, c.baseAddress, op, nil, &system) } } }) != nil, let system else { exit(1) }
let props = waitOp("props", { op in HcsGetComputeSystemProperties(system, op, nil) }) ?? ""
print("props:", props)
let rid = (try? JSONSerialization.jsonObject(with: Data(props.utf8)) as? [String: Any])?["RuntimeId"] as? String ?? ""
print("runtime id:", rid)
var wsa = WSADATA(); WSAStartup(0x0202, &wsa)
var vmid = guid(rid)
// host listener for guest->host 5800
let ls = socket(BROMURE_AF_HYPERV, SOCK_STREAM, BROMURE_HV_PROTOCOL_RAW)
var la = BROMURE_SOCKADDR_HV(Family: ADDRESS_FAMILY(BROMURE_AF_HYPERV), Reserved: 0, VmId: vmid, ServiceId: portGUID(5800))
let brc = withUnsafePointer(to: &la) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(ls, $0, Int32(MemoryLayout<BROMURE_SOCKADDR_HV>.size)) } }
print("bind rc", brc, brc != 0 ? WSAGetLastError() : 0, "listen", listen(ls, 4))
// serial reader
Thread.detachNewThread {
  var h = INVALID_HANDLE_VALUE
  for _ in 0..<100 { h = wstr(pipe).withUnsafeBufferPointer { CreateFileW($0.baseAddress, GENERIC_READ, 0, nil, DWORD(OPEN_EXISTING), 0, nil) }; if h != INVALID_HANDLE_VALUE { break }; Sleep(50) }
  if h == INVALID_HANDLE_VALUE { print("serial: open failed", GetLastError()); return }
  var buf = [UInt8](repeating: 0, count: 4096); var n: DWORD = 0
  while ReadFile(h, &buf, 4096, &n, nil), n > 0 { FileHandle.standardOutput.write(Data(buf[0..<Int(n)])) }
}
guard waitOp("start", { op in HcsStartComputeSystem(system, op, nil) }) != nil else { exit(1) }
print("started in", Date().timeIntervalSince(t0))
let c = accept(ls, nil, nil)
var rb = [UInt8](repeating: 0, count: 256)
let rn = recv(c, &rb, 256, 0)
print("guest->host after", Date().timeIntervalSince(t0), ":", rn > 0 ? String(decoding: rb[0..<Int(rn)], as: UTF8.self) : "recv \(rn) err \(WSAGetLastError())")
closesocket(c)
Sleep(300)
let cs = socket(BROMURE_AF_HYPERV, SOCK_STREAM, BROMURE_HV_PROTOCOL_RAW)
var ca = BROMURE_SOCKADDR_HV(Family: ADDRESS_FAMILY(BROMURE_AF_HYPERV), Reserved: 0, VmId: vmid, ServiceId: portGUID(5801))
let crc = withUnsafePointer(to: &ca) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(cs, $0, Int32(MemoryLayout<BROMURE_SOCKADDR_HV>.size)) } }
print("host->guest connect rc", crc, crc != 0 ? WSAGetLastError() : 0)
_ = "off please\n".withCString { send(cs, $0, 11, 0) }
let en = recv(cs, &rb, 256, 0)
print("host->guest reply:", en > 0 ? String(decoding: rb[0..<Int(en)], as: UTF8.self) : "recv \(en)")
Sleep(1500)
let st = waitOp("props2", { op in HcsGetComputeSystemProperties(system, op, nil) }) ?? "(gone)"
print("after off:", st)
_ = waitOp("terminate", { op in HcsTerminateComputeSystem(system, op, nil) })
HcsCloseComputeSystem(system)
print("done", Date().timeIntervalSince(t0))
