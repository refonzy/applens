import Foundation
import AppKit

struct RawProcess: Identifiable, Sendable {
    let pid: Int32
    let parent: Int32
    let uid: UInt32
    let started: UInt64
    let name: String
    let appPath: String?
    let cpuNS: UInt64?
    let footprint: UInt64?
    let diskRead: UInt64?
    let diskWrite: UInt64?
    var id: String { "\(pid):\(started)" }
    var appName: String { appPath.map{URL(fileURLWithPath:$0).deletingPathExtension().lastPathComponent} ?? name }
    var isApp: Bool { appPath != nil }
}
struct HostTicks: Sendable {
    let busy: UInt64, idle: UInt64
    var total: UInt64 { busy+idle }
}
struct RawSnapshot: Sendable {
    let time: Double
    let processes: [RawProcess]
    let cpu: HostTicks?
    let error: Bool
    var activeRAM: UInt64? = nil
}
struct BytesPair: Sendable, Equatable {
    let read: Double?, write: Double?
    var total: Double? { if let read,let write {return read+write}; return nil }
}
struct Usage: Identifiable, Sendable {
    let process: RawProcess
    let cpu: Double?
    let memory: Double?
    let disk: BytesPair
    var network: BytesPair = .init(read:nil,write:nil)
    var id: String { process.id }
}
struct Metric: Sendable, Equatable {
    let value: Double?
    let observed: Int
    let total: Int
    var partial: Bool { observed > 0 && observed < total }
    static func sum(_ values: [Double?]) -> Metric {
        let known=values.compactMap{$0}
        return Metric(value:known.isEmpty ? nil:known.reduce(0,+),observed:known.count,total:values.count)
    }
}
struct Group: Identifiable, Sendable {
    let id: String
    let name: String
    let appPath: String?
    let members: [Usage]
    let cpu: Metric
    let memory: Metric
    let disk: Metric
    let network: Metric
    let diskIn: Metric
    let diskOut: Metric
    let netIn: Metric
    let netOut: Metric
    init(id:String,name:String,appPath:String?,members:[Usage]){
        self.id=id;self.name=name;self.appPath=appPath;self.members=members
        cpu = .sum(members.map{$0.cpu})
        memory = .sum(members.map{$0.memory})
        disk = .sum(members.map{$0.disk.total})
        network = .sum(members.map{$0.network.total})
        diskIn = .sum(members.map{$0.disk.read})
        diskOut = .sum(members.map{$0.disk.write})
        netIn = .sum(members.map{$0.network.read})
        netOut = .sum(members.map{$0.network.write})
    }
    var pidText: String { members.count==1 ? String(members[0].process.pid) : "\(members.count) processes" }
}

enum Collector {
    static func read() -> RawSnapshot {
        let count=Int(al_capacity())
        let buf=UnsafeMutablePointer<ALRawProcess>.allocate(capacity:count)
        defer{buf.deallocate()}
        let t=ProcessInfo.processInfo.systemUptime
        let n=al_collect(buf,Int32(count))
        var result:[RawProcess]=[]
        if n>0 {
            result.reserveCapacity(Int(n))
            for i in 0..<Int(n){
                let ptr=buf.advanced(by:i), p=ptr.pointee
                let name=String(cString:al_name(ptr)), app=String(cString:al_app_path(ptr))
                result.append(.init(pid:p.pid,parent:p.ppid,uid:p.uid,started:p.start_id,name:name,
                                    appPath:app.isEmpty ? nil:app,
                                    cpuNS:p.has_cpu != 0 ? p.cpu_ns:nil,
                                    footprint:p.has_memory != 0 ? p.footprint:nil,
                                    diskRead:p.has_disk != 0 ? p.read_bytes:nil,
                                    diskWrite:p.has_disk != 0 ? p.write_bytes:nil))
            }
        }
        let h=al_host_cpu()
        let host:HostTicks?=h.valid != 0 ? HostTicks(busy:h.user+h.system+h.nice,idle:h.idle):nil
        let active=al_active_wired_compressed()
        return .init(time:t,processes:result,cpu:host,error:n<0,activeRAM:active == UInt64.max || active > ProcessInfo.processInfo.physicalMemory ? nil:active)
    }
    static func rate(_ new:UInt64?,_ old:UInt64?,_ seconds:Double) -> Double? {
        guard let new,let old,new>=old,seconds>0.05,seconds<60 else{return nil}
        return Double(new-old)/seconds
    }
    static func usage(new:RawSnapshot,old:RawSnapshot?) -> [Usage] {
        let oldMap=Dictionary((old?.processes ?? []).map{($0.pid,$0)}, uniquingKeysWith:{_,new in new})
        let dt=new.time-(old?.time ?? new.time)
        return new.processes.map{p in
            let previous=oldMap[p.pid].flatMap{ $0.started == p.started && p.started != 0 ? $0:nil }
            var cpu=rate(p.cpuNS,previous?.cpuNS,dt).map{$0/1e9*100}
            if let x=cpu,x>Double(ProcessInfo.processInfo.activeProcessorCount)*115{cpu=nil}
            return Usage(process:p,cpu:cpu,memory:p.footprint.map{Double($0)},
                         disk:.init(read:rate(p.diskRead,previous?.diskRead,dt),write:rate(p.diskWrite,previous?.diskWrite,dt)))
        }
    }
    static func hostCPU(new:HostTicks?,old:HostTicks?) -> Double? {
        guard let new,let old,new.busy>=old.busy,new.idle>=old.idle,new.total>old.total else{return nil}
        return Double(new.busy-old.busy)/Double(new.total-old.total)*100
    }
    static func groups(_ rows:[Usage],processMode:Bool) -> [Group] {
        let buckets=Dictionary(grouping:rows){u in
            if processMode{return "pid:"+u.id}
            // Only group by an actual bundle root, never by similar-looking names.
            return u.process.appPath.map{"app:"+$0} ?? "pid:"+u.id
        }
        return buckets.map{id,items in
            let p=items[0].process
            return Group(id:id,name:processMode ? p.name:p.appName,appPath:p.appPath,members:items.sorted{$0.process.pid<$1.process.pid})
        }
    }
}

struct NetworkResult: Sendable {
    let rates:[Int32:BytesPair]
    let at:Double
    let identity:[Int32:UInt64]
    let status:String
    let available:Bool
}
enum NetworkSampler {
    // nettop -d prints lifetime counters on its initial frame, then per-interval deltas.
    // Parse the second frame only. No remote addresses, ports, DNS, or payloads are requested.
    static func csv(_ line:String)->[String] {
        var fields:[String]=[],value="",quoted=false
        var index=line.startIndex
        while index<line.endIndex {
            let c=line[index]
            if c=="\"" {
                let next=line.index(after:index)
                if quoted,next<line.endIndex,line[next]=="\"" {value.append("\"");index=next}
                else{quoted.toggle()}
            } else if c=="," && !quoted {fields.append(value);value=""}
            else{value.append(c)}
            index=line.index(after:index)
        }
        fields.append(value);return fields
    }
    static func parse(_ output:String,seconds:Double=1)->[Int32:BytesPair]? {
        guard seconds>0 else{return nil}
        var frames=0, inColumn:Int?,outColumn:Int?,last:[Int32:BytesPair]=[:]
        for line in output.split(whereSeparator:\.isNewline){
            let parts=csv(String(line))
            if let i=parts.firstIndex(of:"bytes_in"),let o=parts.firstIndex(of:"bytes_out"){
                frames+=1;inColumn=i;outColumn=o;last=[:];continue
            }
            guard frames>=2,let i=inColumn,let o=outColumn,parts.count>max(i,o),
                  let suffix=parts[0].split(separator:".").last,let pid=Int32(suffix),pid>0 else{continue}
            func rate(_ s:String)->Double?{guard let n=Double(s.trimmingCharacters(in:.whitespaces)),n.isFinite,n>=0 else{return nil};return n/seconds}
            last[pid] = .init(read:rate(parts[i]),write:rate(parts[o]))
        }
        return frames>=2 ? last:nil
    }
    static func read(identity:[Int32:UInt64])->NetworkResult {
        let process=Process(),output=Pipe(),err=FileHandle.nullDevice
        process.executableURL=URL(fileURLWithPath:"/usr/bin/nettop")
        process.arguments=["-P","-L","2","-d","-n","-x","-J","bytes_in,bytes_out","-s","1"]
        process.standardOutput=output;process.standardError=err
        let now={ProcessInfo.processInfo.systemUptime}
        do{try process.run()}catch{return .init(rates:[:],at:now(),identity:identity,status:"Network unavailable",available:false)}
        // Kill only our own sampler if it does not exit; never keep an orphan nettop running.
        let timeout=DispatchWorkItem{if process.isRunning{process.terminate()}}
        DispatchQueue.global().asyncAfter(deadline:.now()+5,execute:timeout)
        let bytes=output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit();timeout.cancel()
        guard process.terminationStatus==0,let text=String(data:bytes,encoding:.utf8),let rates=parse(text) else{
            return .init(rates:[:],at:now(),identity:identity,status:"Network unavailable on this Mac",available:false)
        }
        return .init(rates:rates,at:now(),identity:identity,status:"1 s network sample",available:true)
    }
}


func safeCSVField(_ value:String)->String {
    let trimmed=value.trimmingCharacters(in:.whitespacesAndNewlines)
    let guarded=trimmed.first.map{"=+-@".contains($0)} == true ? "'"+value:value
    return "\""+guarded.replacingOccurrences(of:"\"",with:"\"\"")+"\""
}


struct ResourceRule: Codable, Equatable, Sendable {
    var cpuPercent: Double? = nil
    var memoryMB: Double? = nil
    var requestQuit = false
    var valid: Bool {
        let cpuOK = cpuPercent.map { $0.isFinite && $0 >= 1 && $0 <= 100 } ?? true
        let memOK = memoryMB.map { $0.isFinite && $0 >= 64 && $0 <= 1048576 } ?? true
        return cpuOK && memOK && (cpuPercent != nil || memoryMB != nil)
    }
    func exceeded(cpu: Metric, memory: Metric, cores: Int) -> Bool {
        let cpuHigh = cpuPercent.map { limit in cpu.value.map { $0 / Double(max(1,cores)) > limit } ?? false } ?? false
        let memoryHigh = memoryMB.map { limit in memory.value.map { $0 / 1048576 > limit } ?? false } ?? false
        return cpuHigh || memoryHigh
    }
    func uncertain(cpu: Metric, memory: Metric) -> Bool {
        (cpuPercent != nil && (cpu.value == nil || cpu.partial)) ||
        (memoryMB != nil && (memory.value == nil || memory.partial))
    }
}
struct EndTarget: Identifiable, Equatable, Sendable {
    let pid: Int32
    let started: UInt64
    let name: String
    let path: String
    var id: String { "\(pid):\(started)" }
}
enum AppActions {
    static func allowedPath(_ path: String) -> Bool {
        let resolved=URL(fileURLWithPath:path).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasSuffix(".app"), resolved.hasPrefix("/") else {return false}
        return !["/System/","/usr/","/bin/","/sbin/","/Library/Apple/","/private/var/db/"].contains {resolved.hasPrefix($0)}
    }
    @MainActor static func running(_ target: EndTarget) -> NSRunningApplication? {
        guard allowedPath(target.path), al_matches_owned_process(target.pid,target.started) != 0,
              let app=NSRunningApplication(processIdentifier:target.pid), !app.isTerminated,
              app.activationPolicy == .regular,
              let path=app.bundleURL?.standardizedFileURL.path,
              URL(fileURLWithPath:target.path).resolvingSymlinksInPath().standardizedFileURL.path ==
                URL(fileURLWithPath:path).resolvingSymlinksInPath().standardizedFileURL.path
        else{return nil}
        return app
    }
    @MainActor static func target(_ group: Group) -> EndTarget? {
        guard let path=group.appPath, allowedPath(path) else{return nil}
        // One app instance only. Do not silently end helpers, unrelated PIDs, or every instance.
        let candidates = group.members.compactMap { u -> EndTarget? in
            let p=u.process
            guard p.uid == al_current_uid(),p.started != 0,p.pid > 1,p.pid != ProcessInfo.processInfo.processIdentifier else{return nil}
            let t=EndTarget(pid:p.pid,started:p.started,name:group.name,path:path)
            return running(t) != nil ? t:nil
        }
        return candidates.count == 1 ? candidates[0]:nil
    }
    @MainActor static func end(_ target:EndTarget,force:Bool)->Bool {
        guard let app=running(target),al_matches_owned_process(target.pid,target.started) != 0 else{return false}
        return force ? app.forceTerminate():app.terminate()
    }
}
enum SelfTests {
    static func run() {
        func raw(_ start:UInt64,_ cpu:UInt64?,_ read:UInt64?,_ mem:UInt64?=100)->RawProcess {
            .init(pid:99,parent:1,uid:501,started:start,name:"Test",appPath:"/Applications/Test.app",cpuNS:cpu,footprint:mem,diskRead:read,diskWrite:read)
        }
        let a=RawSnapshot(time:1,processes:[raw(123,1000000000,1000)],cpu:.init(busy:20,idle:80),error:false)
        let b=RawSnapshot(time:3,processes:[raw(123,2000000000,3000)],cpu:.init(busy:80,idle:120),error:false)
        let u=Collector.usage(new:b,old:a)[0]
        precondition(u.cpu==50 && u.disk.read==1000 && u.memory==100)
        precondition(Collector.usage(new:a,old:nil)[0].cpu==nil)
        let reused=RawSnapshot(time:3,processes:[raw(999,2000000000,3000)],cpu:nil,error:false)
        precondition(Collector.usage(new:reused,old:a)[0].cpu==nil)
        precondition(Collector.rate(1,100,2)==nil && Collector.rate(100,1,90)==nil)
        precondition(Collector.hostCPU(new:b.cpu,old:a.cpu)==60)
        precondition(Metric.sum([1,nil,2]).value==3 && Metric.sum([1,nil,2]).partial)
        precondition(Metric.sum([nil,nil]).value==nil)
        let parsed=NetworkSampler.parse(",bytes_in,bytes_out,\nFoo.99,99555,99999,\n,bytes_in,bytes_out,\n\"Foo, Helper.99\",150,275,\nNo PID,5,2,\nBad.50,-5,0,")
        precondition(parsed?[99] == .init(read:150,write:275) && parsed?[50]?.read==nil && parsed?.count==2)
        precondition(NetworkSampler.parse(",bytes_in,bytes_out,\nFoo.99,555,111,")==nil)
        precondition(NetworkSampler.parse(",bytes_out,bytes_in,\nFoo.99,9,8,\n,bytes_out,bytes_in,\nFoo.99,4,2,")?[99] == .init(read:2,write:4))
        precondition(Collector.groups([u],processMode:false)[0].name=="Test")
        precondition(Collector.groups([u],processMode:true)[0].id.hasPrefix("pid:"))
        precondition(safeCSVField("  =SUM(1,2)")=="\"'  =SUM(1,2)\"")
        precondition(safeCSVField("A, B")=="\"A, B\"")
        let rule=ResourceRule(cpuPercent:20,memoryMB:512,requestQuit:false)
        precondition(rule.valid)
        precondition(rule.exceeded(cpu:.sum([240]),memory:.sum([100]),cores:8))
        precondition(rule.exceeded(cpu:.sum([0]),memory:.sum([600*1048576]),cores:8))
        precondition(!rule.exceeded(cpu:.sum([160]),memory:.sum([512*1048576]),cores:8))
        precondition(rule.uncertain(cpu:.sum([nil]),memory:.sum([1])))
        precondition(rule.uncertain(cpu:.sum([0,nil]),memory:.sum([1])))
        precondition(!ResourceRule(cpuPercent:101).valid)
        precondition(!ResourceRule(memoryMB:0).valid)
        precondition(!ResourceRule().valid)
        precondition(AppActions.allowedPath("/Applications/Test.app"))
        precondition(!AppActions.allowedPath("/System/Applications/Finder.app"))
        precondition(!AppActions.allowedPath("/usr/bin/thing"))
        precondition(al_matches_owned_process(1,1)==0)
        precondition(al_matches_owned_process(ProcessInfo.processInfo.processIdentifier,1)==0)
        print("AppLens: 28 checks passed (rates, PID reuse, CSV, network, grouping, limits and action guards).")
    }
}
