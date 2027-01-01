import AppKit
import SwiftUI
import Combine

enum SortMetric:String,CaseIterable,Identifiable {case cpu="CPU",memory="Memory",disk="Disk",network="Network",name="Name";var id:String{rawValue}}
enum Page:String,CaseIterable,Identifiable {case processes="Processes",performance="Performance",limits="Limits";var id:String{rawValue}}
enum Scope:String,CaseIterable,Identifiable {case apps="Apps & services",processes="Processes";var id:String{rawValue}}
func dataText(_ value:Double?,rate:Bool=false)->String{
    guard let value else{return "—"}
    let suffix=rate ? "/s":""
    if value<1024{return String(format:"%.0f B%@",value,suffix)}
    if value<1048576{return String(format:"%.1f KB%@",value/1024,suffix)}
    if value<1073741824{return String(format:"%.1f MB%@",value/1048576,suffix)}
    return String(format:"%.2f GB%@",value/1073741824,suffix)
}
func metricText(_ m:Metric,rate:Bool=false,cpu:Bool=false)->String{
    guard let v=m.value else{return "—"}
    let value=cpu ? String(format:"%.1f%%",v):dataText(v,rate:rate)
    return (m.partial ? "~":"")+value
}
@MainActor
final class MonitorModel:ObservableObject {
    @Published var all:[Usage]=[]
    @Published var hostCPU:Double?
    @Published var activeRAM:Double?
    @Published var networkStatus="Waiting for sample"
    @Published var networkAvailable=false
    @Published var updated:Date?
    @Published var scanError=false
    @Published var paused=false {didSet{if paused{stopTimer()}else{resetSampler()}}}
    @Published var showingSettings=false
    @Published var selection:String?
    @Published var query=""
    @Published var scope=Scope(rawValue:UserDefaults.standard.string(forKey:"scope") ?? "") ?? .apps {didSet{UserDefaults.standard.set(scope.rawValue,forKey:"scope");selection=nil}}
    @Published var sort=SortMetric(rawValue:UserDefaults.standard.string(forKey:"sort") ?? "") ?? .cpu {didSet{UserDefaults.standard.set(sort.rawValue,forKey:"sort")}}
    @Published var descending=UserDefaults.standard.object(forKey:"descending") as? Bool ?? true {didSet{UserDefaults.standard.set(descending,forKey:"descending")}}
    @Published var includeSystem=UserDefaults.standard.bool(forKey:"includeSystem"){didSet{UserDefaults.standard.set(includeSystem,forKey:"includeSystem")}}
    @Published var networkEnabled=UserDefaults.standard.object(forKey:"networkEnabled") as? Bool ?? true{didSet{
        UserDefaults.standard.set(networkEnabled,forKey:"networkEnabled")
        netGeneration+=1;net=nil
        networkAvailable=false;networkStatus=networkEnabled ? "Waiting for sample":"Network off"
        mergeNet()
        if networkEnabled && !paused{refresh()}
    }}
    @Published var interval=UserDefaults.standard.object(forKey:"interval") as? Double ?? 3{didSet{
        UserDefaults.standard.set(interval,forKey:"interval");if !paused{resetSampler()}
    }}
    @Published var compact=UserDefaults.standard.bool(forKey:"compact"){didSet{UserDefaults.standard.set(compact,forKey:"compact")}}
    @Published var showPID=UserDefaults.standard.object(forKey:"showPID") as? Bool ?? true{didSet{UserDefaults.standard.set(showPID,forKey:"showPID")}}
    @Published var feedback=""
    @Published var page:Page = .processes
    @Published var pendingEnd:PendingEnd?
    @Published var ruleSheet:RuleSheet?
    @Published var rules:[String:ResourceRule] = {
        guard let data=UserDefaults.standard.data(forKey:"resourceRules"),
              let saved=try? JSONDecoder().decode([String:ResourceRule].self,from:data) else{return [:]}
        return saved.filter{$0.value.valid}
    }()
    @Published var above:Set<String>=[]
    @Published var cpuHistory:[Double?]=[]
    @Published var memoryHistory:[Double?]=[]
    private var streak:[String:Int]=[:]
    private var quitRequested:Set<String>=[]
    func rule(for g:Group)->ResourceRule? {g.appPath.flatMap{rules[$0]}}
    func setRule(_ path:String,_ rule:ResourceRule?) {
        if let rule,rule.valid {rules[path]=rule}else{rules.removeValue(forKey:path)}
        if let data=try? JSONEncoder().encode(rules){UserDefaults.standard.set(data,forKey:"resourceRules")}
        streak[path]=nil;quitRequested.remove(path);above.remove(path)
        feedback=rule == nil ? "Resource threshold removed.":"Resource threshold saved."
    }
    func evaluateRules(){
        let groups=Collector.groups(all.filter{$0.process.uid == uid},processMode:false)
        var now:Set<String>=[]
        var checked:Set<String>=[]
        for g in groups {
            guard let path=g.appPath,let rule=rules[path] else{continue}
            checked.insert(path)
            if rule.exceeded(cpu:g.cpu,memory:g.memory,cores:cores){
                now.insert(path);streak[path,default:0]+=1
                if rule.requestQuit,streak[path,default:0]>=3,!quitRequested.contains(path),
                   let t=AppActions.target(g) {
                    quitRequested.insert(path)
                    let accepted=AppActions.end(t,force:false)
                    feedback=accepted ? "Limit exceeded: asked \(g.name) to quit." : "Quit request not accepted for \(g.name)."
                }
            }else{streak[path]=nil;quitRequested.remove(path)}
        }
        for path in Array(streak.keys) where !checked.contains(path) {streak[path]=nil;quitRequested.remove(path)}
        above=now
    }
    func sendEnd(_ target:EndTarget,force:Bool){
        let accepted=AppActions.end(target,force:force)
        feedback=accepted ? (force ? "Force Quit requested for \(target.name).":"Quit requested for \(target.name).") : "App changed, quit, or denied the request."
        if accepted {
            DispatchQueue.main.asyncAfter(deadline:.now()+1){[weak self] in
                guard let self else{return}
                if AppActions.running(target)==nil{self.feedback="\(target.name) is no longer running."}
                else {self.feedback="\(target.name) is still running; check for a save dialog."}
                self.refresh()
            }
        }
    }
    let physical=Double(ProcessInfo.processInfo.physicalMemory)
    let cores=ProcessInfo.processInfo.activeProcessorCount
    private var prior:RawSnapshot?, timer:Timer?, busy=false, netBusy=false, net:NetworkResult?
    private var netGeneration=0
    private let sampleQueue=DispatchQueue(label:"AppLens.sample",qos:.utility)
    private let netQueue=DispatchQueue(label:"AppLens.network",qos:.utility)
    private let uid=al_current_uid()
    init(){if ![2.0,3.0,5.0,10.0].contains(interval){interval=3};resetSampler()}
    func stopTimer(){timer?.invalidate();timer=nil;netGeneration+=1;streak.removeAll()}
    func resetSampler(){
        stopTimer();prior=nil;net=nil;mergeNet()
        refresh()
        timer=Timer.scheduledTimer(withTimeInterval:interval,repeats:true){[weak self] _ in Task{@MainActor in self?.refresh()}}
        timer?.tolerance=interval*0.2
    }
    func refresh(){
        if !paused && !busy{
            busy=true
            sampleQueue.async{[weak self] in
                let raw=Collector.read()
                Task{@MainActor in
                    guard let self else{return};self.busy=false
                    guard !self.paused else{return}
                    self.scanError=raw.error
                    if raw.error{self.streak.removeAll();return}
                    self.hostCPU=Collector.hostCPU(new:raw.cpu,old:self.prior?.cpu)
                    self.activeRAM=raw.activeRAM.map{Double($0)}
                    self.all=Collector.usage(new:raw,old:self.prior)
                    self.prior=raw;self.updated=Date()
                    self.cpuHistory.append(self.hostCPU);self.memoryHistory.append(self.activeRAM.map{$0/self.physical*100})
                    if self.cpuHistory.count>60{self.cpuHistory.removeFirst();self.memoryHistory.removeFirst()}
                    self.evaluateRules()
                    self.mergeNet();self.startNet()
                }
            }
        }
    }
    func startNet(){
        guard networkEnabled,!netBusy,!paused,let prior else{return}
        netBusy=true
        let generation=netGeneration
        let ids=Dictionary(prior.processes.map{($0.pid,$0.started)},uniquingKeysWith:{_,new in new})
        netQueue.async{[weak self] in
            let result=NetworkSampler.read(identity:ids)
            Task{@MainActor in
                guard let self else{return};self.netBusy=false
                guard generation==self.netGeneration,self.networkEnabled,!self.paused else{return}
                self.net=result;self.networkStatus=result.status;self.networkAvailable=result.available;self.mergeNet()
            }
        }
    }
    func mergeNet(){
        let active=net.flatMap{ !networkEnabled || !$0.available || ProcessInfo.processInfo.systemUptime-$0.at>interval+4 ? nil:$0}
        all=all.map{u in
            var copy=u
            copy.network = .init(read:nil,write:nil)
            if let active,active.identity[u.process.pid]==u.process.started,u.process.started != 0,let pair=active.rates[u.process.pid]{copy.network=pair}
            return copy
        }
    }
    var scoped:[Usage]{all.filter{includeSystem || $0.process.uid==uid}}
    var filtered:[Group]{
        let result=Collector.groups(scoped,processMode:scope == .processes).filter{g in
            query.isEmpty || g.name.localizedCaseInsensitiveContains(query) || g.members.contains{$0.process.name.localizedCaseInsensitiveContains(query)||String($0.process.pid)==query}
        }
        let chosen=sort, reverse=descending
        return result.sorted{a,b in
            if chosen == .name{let cmp=a.name.localizedCaseInsensitiveCompare(b.name);if cmp == .orderedSame{return a.id<b.id};return reverse ? cmp == .orderedDescending : cmp == .orderedAscending}
            func value(_ g:Group)->Double?{switch chosen{case .cpu:return g.cpu.value;case .memory:return g.memory.value;case .disk:return g.disk.value;case .network:return g.network.value;case .name:return nil}}
            let x=value(a),y=value(b)
            if x==nil && y != nil{return false}
            if x != nil && y==nil{return true}
            if x==y{let cmp=a.name.localizedCaseInsensitiveCompare(b.name);return cmp == .orderedSame ? a.id<b.id:cmp == .orderedAscending}
            return reverse ? x!>y!:x!<y!
        }
    }
    var selected:Group?{filtered.first{$0.id==selection}}
    var knownMemory:Metric{.sum(scoped.map{$0.memory})}
    var knownDisk:Metric{.sum(scoped.map{$0.disk.total})}
    var knownNet:Metric{.sum(scoped.map{$0.network.total})}
    func sortBy(_ metric:SortMetric){if sort==metric{descending.toggle()}else{sort=metric;descending=metric != .name}}
    func copyCSV(){
        let rows=filtered
        func escape(_ x:String)->String{safeCSVField(x)}
        func raw(_ value:Double?)->String{value.map{String(format:"%.3f",$0)} ?? ""}
        var lines=["name,process_count,cpu_percent_one_core,physical_footprint_bytes,disk_read_bytes_per_s,disk_write_bytes_per_s,net_received_bytes_per_s,net_sent_bytes_per_s,memory_coverage,cpu_coverage,network_coverage"]
        for g in rows{lines.append([escape(g.name),String(g.members.count),raw(g.cpu.value),raw(g.memory.value),raw(g.diskIn.value),raw(g.diskOut.value),raw(g.netIn.value),raw(g.netOut.value),escape("\(g.memory.observed)/\(g.memory.total)"),escape("\(g.cpu.observed)/\(g.cpu.total)"),escape("\(g.network.observed)/\(g.network.total)")].joined(separator:","))}
        NSPasteboard.general.clearContents();NSPasteboard.general.setString(lines.joined(separator:"\n"),forType:.string);feedback="CSV copied."
    }
}
struct Card:View{
    let title:String,value:String,note:String,icon:String,color:Color
    var body:some View{
        VStack(alignment:.leading,spacing:7){
            Label(title,systemImage:icon).font(.caption.weight(.medium)).foregroundStyle(color)
            Text(value).font(.system(size:26,weight:.semibold,design:.rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
            Text(note).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }.padding(13).frame(maxWidth:.infinity,alignment:.leading).background(.quaternary.opacity(0.48),in:RoundedRectangle(cornerRadius:12))
    }
}
@MainActor final class AppIconCache {
    static let shared=AppIconCache()
    private let cache=NSCache<NSString,NSImage>()
    private init(){cache.countLimit=128}
    func icon(path:String?)->NSImage?{
        guard let path else{return nil}
        let key=path as NSString
        if let icon=cache.object(forKey:key){return icon}
        let source=NSWorkspace.shared.icon(forFile:path)
        let thumbnail=NSImage(size:NSSize(width:32,height:32),flipped:false){rect in
            source.draw(in:rect,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:true,hints:[.interpolation:NSImageInterpolation.high]);return true
        }
        cache.setObject(thumbnail,forKey:key);return thumbnail
    }
}
struct PendingEnd:Identifiable {let target:EndTarget;let force:Bool;var id:String{target.id}}
final class LimitDraft:ObservableObject {
    @Published var cpuOn=false
    @Published var ramOn=false
    @Published var cpu=25.0
    @Published var ram=1024.0
    @Published var requestQuit=false
    var rule:ResourceRule{ResourceRule(cpuPercent:cpuOn ? cpu:nil,memoryMB:ramOn ? ram:nil,requestQuit:requestQuit)}
}
struct LimitEditor:View {
    let path:String
    let name:String
    let initial:ResourceRule?
    let save:(ResourceRule?)->Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft=LimitDraft()
    var body:some View {
        VStack(alignment:.leading,spacing:15){
            Text("Resource thresholds").font(.title2.bold())
            Text(name).font(.headline)
            Toggle("CPU threshold",isOn:$draft.cpuOn)
            HStack {Slider(value:$draft.cpu,in:1...100,step:1);Text("\(Int(draft.cpu))%").monospacedDigit().frame(width:65,alignment:.trailing)}.disabled(!draft.cpuOn)
            Text("Percent of total CPU capacity (all cores).").font(.caption).foregroundStyle(.secondary)
            Toggle("RAM footprint threshold",isOn:$draft.ramOn)
            HStack{TextField("Memory in MB",value:$draft.ram,format:.number).textFieldStyle(.roundedBorder).frame(width:110);Text("MiB");Spacer()}.disabled(!draft.ramOn)
            Divider()
            Toggle("Request normal quit after 3 consecutive samples over a threshold",isOn:$draft.requestQuit)
            Text("Alerts are shown in AppLens while sampling. macOS does not offer hard per-app CPU/RAM caps for already-running apps. Normal quit may display a save dialog; AppLens will never automatically force quit.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                if initial != nil {Button("Remove",role:.destructive){save(nil);dismiss()}}
                Spacer();Button("Cancel"){dismiss()}
                Button("Save"){save(draft.rule);dismiss()}.buttonStyle(.borderedProminent)
                    .disabled(!draft.rule.valid)
            }
        }.padding(23).frame(width:460)
        .onAppear{if let initial{draft.cpuOn=initial.cpuPercent != nil;draft.ramOn=initial.memoryMB != nil;draft.cpu=initial.cpuPercent ?? 25;draft.ram=initial.memoryMB ?? 1024;draft.requestQuit=initial.requestQuit}}
    }
}
struct GraphCard:View {
    let title:String
    let value:String
    let samples:[Double?]
    let color:Color
    var body:some View{
        VStack(alignment:.leading,spacing:9){
            HStack{Text(title).font(.headline);Spacer();Text(value).font(.title2.monospacedDigit().weight(.semibold)).foregroundStyle(color)}
            GeometryReader {geo in
                ZStack{
                    Path{p in for n in 0...4 {let y=geo.size.height*CGFloat(n)/4;p.move(to:.init(x:0,y:y));p.addLine(to:.init(x:geo.size.width,y:y))}}.stroke(.secondary.opacity(0.15),lineWidth:1)
                    Path{p in
                        var connected=false
                        for (i,v) in samples.enumerated(){
                            guard let v else {connected=false;continue}
                            let pt=CGPoint(x:geo.size.width*CGFloat(i+max(0,60-samples.count))/59,y:geo.size.height*(1-CGFloat(min(100,max(0,v)))/100))
                            if connected{p.addLine(to:pt)}else{p.move(to:pt);connected=true}
                        }
                    }.stroke(color,style:StrokeStyle(lineWidth:2,lineJoin:.round))
                }
            }.frame(height:110)
            HStack{Text("Last 60 samples");Spacer();Text("Now")}.font(.caption2).foregroundStyle(.secondary)
        }.padding(16).background(.background,in:RoundedRectangle(cornerRadius:12)).overlay{RoundedRectangle(cornerRadius:12).stroke(.quaternary,lineWidth:1)}
    }
}
struct RuleSheet:Identifiable {let path:String;let name:String;var id:String{path}}
struct LensView:View{
    @ObservedObject var model:MonitorModel
    private let accent=Color(red:0.26,green:0.67,blue:0.88)
    var body:some View{
        VStack(spacing:0){
            HStack(spacing:11){
                Image(nsImage:NSImage(named:NSImage.applicationIconName) ?? NSImage()).resizable().scaledToFit().frame(width:38,height:38)
                VStack(alignment:.leading,spacing:1){Text("AppLens").font(.title2.weight(.semibold));Text("Task & resource manager").font(.caption).foregroundStyle(.secondary)}
                Spacer()
                if model.showingSettings {Button("Done"){model.showingSettings=false}.buttonStyle(.borderedProminent)}
                else{
                    Button{model.paused.toggle()}label:{Label(model.paused ? "Resume":"Pause",systemImage:model.paused ? "play.fill":"pause.fill")}
                    Button{model.showingSettings=true}label:{Label("Settings",systemImage:"gearshape")}
                }
            }.padding(17)
            Divider()
            if model.showingSettings{settings}
            else {
                HStack{
                    Picker("View",selection:$model.page){ForEach(Page.allCases){Text($0.rawValue).tag($0)}}.pickerStyle(.segmented).labelsHidden().frame(maxWidth:370)
                    Spacer()
                    if !model.above.isEmpty {Label("\(model.above.count) over threshold",systemImage:"exclamationmark.triangle.fill").font(.caption.weight(.semibold)).foregroundStyle(.orange)}
                }.padding(.horizontal,17).padding(.top,12)
                switch model.page {case .processes:dashboard;case .performance:performance;case .limits:limits}
            }
        }.frame(minWidth:700,idealWidth:860,minHeight:480,idealHeight:650).background(Color(nsColor:.windowBackgroundColor))
        .alert(item:$model.pendingEnd){request in
            Alert(title:Text(request.force ? "Force quit \(request.target.name)?":"Quit \(request.target.name)?"),
                  message:Text(request.force ? "Unsaved work may be lost. Only the selected app instance (PID \(request.target.pid)) will be targeted.":"The app can ask you to save changes."),
                  primaryButton:request.force ? .destructive(Text("Force Quit")){model.sendEnd(request.target,force:true)}:.default(Text("Quit")){model.sendEnd(request.target,force:false)},
                  secondaryButton:.cancel())
        }
        .sheet(item:$model.ruleSheet){item in LimitEditor(path:item.path,name:item.name,initial:model.rules[item.path]){rule in model.setRule(item.path,rule)}}
    }
    private var dashboard:some View{
        VStack(alignment:.leading,spacing:12){
            HStack(spacing:10){
                Card(title:"System CPU",value:model.hostCPU.map{String(format:"%.1f%%",$0)} ?? "—",note:"Across \(model.cores) logical cores",icon:"cpu",color:accent)
                Card(title:"RAM in use (est.)",value:dataText(model.activeRAM),note:"Active, wired, compressed",icon:"memorychip",color:.purple).help("Approximate active, wired and compressed physical RAM. Installed: \(dataText(model.physical)). Per-process footprints are not additive physical RAM usage.")
                Card(title:"Disk activity",value:metricText(model.knownDisk,rate:true),note:"Visible • read + write",icon:"internaldrive",color:.orange)
                Card(title:"Network activity",value:metricText(model.knownNet,rate:true),note:model.networkEnabled ? "Sampled • in + out":"Disabled",icon:"network",color:.teal)
            }
            HStack(spacing:10){
                Picker("View",selection:$model.scope){ForEach(Scope.allCases){Text($0.rawValue).tag($0)}}.pickerStyle(.segmented).labelsHidden().frame(width:245)
                Spacer()
                TextField("Search app, process or PID",text:$model.query).textFieldStyle(.roundedBorder).frame(maxWidth:235)
                    .accessibilityIdentifier("search")
                if let g=model.selected, let t=AppActions.target(g) {
                    Button{model.pendingEnd=PendingEnd(target:t,force:true)}label:{Label("End task",systemImage:"xmark.circle")}.buttonStyle(.bordered).foregroundStyle(.red)
                }
                Menu{ForEach(SortMetric.allCases){metric in Button(metric.rawValue){model.sortBy(metric)}}}label:{Label("Sort: \(model.sort.rawValue)",systemImage:"arrow.up.arrow.down")}
            }
            let rows=model.filtered
            HStack{
                Text("\(rows.count) \(model.scope == .apps ? "groups":"processes")").font(.caption.weight(.medium))
                Spacer()
                if model.scanError{Text("Process data unavailable").font(.caption).foregroundStyle(.orange)}
                else if model.paused{Label("Paused",systemImage:"pause.circle").font(.caption).foregroundStyle(.orange)}
                else{Label(model.updated==nil ? "Sampling…":"Live",systemImage:"circle.fill").font(.caption).foregroundStyle(.green)}
                Text(model.networkStatus).font(.caption2).foregroundStyle(.secondary)
            }
            VStack(spacing:0){
                HStack(spacing:8){
                    title("Name",.name).frame(maxWidth:.infinity,alignment:.leading)
                    if model.showPID{Text("PID / count").frame(width:91,alignment:.trailing)}
                    title("CPU %",.cpu).frame(width:85,alignment:.trailing)
                    title("Memory",.memory).frame(width:100,alignment:.trailing)
                    title("Disk / s",.disk).frame(width:100,alignment:.trailing)
                    title("Network / s",.network).frame(width:108,alignment:.trailing)
                }.font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal,11).padding(.vertical,10).background(.quaternary.opacity(0.45))
                Divider()
                ScrollView{
                    if rows.isEmpty{VStack(spacing:8){Image(systemName:model.query.isEmpty ? "waveform.path":"magnifyingglass").font(.largeTitle).foregroundStyle(.secondary);Text(model.query.isEmpty ? "Collecting process information…":"No matching processes").foregroundStyle(.secondary)}.frame(maxWidth:.infinity).padding(40)}
                    LazyVStack(spacing:0){
                        ForEach(rows){g in
                            Button{model.selection=g.id}label:{row(g)}.buttonStyle(.plain)
                                .contextMenu{
                                    if let t=AppActions.target(g) {
                                        Button("Quit"){model.pendingEnd=PendingEnd(target:t,force:false)}
                                        Button("Force Quit",role:.destructive){model.pendingEnd=PendingEnd(target:t,force:true)}
                                    }
                                    if let path=g.appPath {Button("Set resource thresholds"){model.ruleSheet=RuleSheet(path:path,name:g.name)}}
                                }
                            Divider().opacity(0.4)
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }.background(.background,in:RoundedRectangle(cornerRadius:12))
              .clipShape(RoundedRectangle(cornerRadius:12)).overlay{RoundedRectangle(cornerRadius:12).stroke(.quaternary,lineWidth:1)}
            if let selected=model.selected {detail(selected)}
            HStack{
                Text("CPU % = all cores.  ~ partial.  — unavailable.").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Copy CSV"){model.copyCSV()}.buttonStyle(.borderless)
                if !model.feedback.isEmpty{Text(model.feedback).font(.caption2).foregroundStyle(.secondary)}
            }
        }.padding(17)
    }
    private func title(_ label:String,_ metric:SortMetric)->some View{
        Button{model.sortBy(metric)}label:{HStack(spacing:3){Text(label);if model.sort==metric{Image(systemName:model.descending ? "chevron.down":"chevron.up").font(.system(size:9,weight:.semibold))}}}.buttonStyle(.plain)
    }
    private func row(_ g:Group)->some View{
        HStack(spacing:8){
            HStack(spacing:10){
                if let icon=AppIconCache.shared.icon(path:g.appPath) {
                    Image(nsImage:icon).resizable().scaledToFit().frame(width:29,height:29)
                }else{
                    Image(systemName:"terminal.fill").font(.system(size:16)).frame(width:29,height:29).foregroundStyle(accent).background(accent.opacity(0.12),in:RoundedRectangle(cornerRadius:7))
                }
                VStack(alignment:.leading,spacing:2){HStack(spacing:5){Text(g.name).font(.subheadline.weight(.medium)).lineLimit(1);if let path=g.appPath, model.above.contains(path){Image(systemName:"exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)}else if model.rule(for:g) != nil{Image(systemName:"gauge.with.dots.needle.33percent").font(.caption2).foregroundStyle(.secondary)}};if !model.compact&&g.members.count>1{Text("\(g.members.count) processes").font(.caption2).foregroundStyle(.secondary)}}
                Spacer(minLength:0)
            }.frame(maxWidth:.infinity,alignment:.leading)
            if model.showPID{Text(g.pidText).font(.caption).foregroundStyle(.secondary).frame(width:91,alignment:.trailing).lineLimit(1)}
            Text(metricText(.init(value:g.cpu.value.map{$0/Double(max(1,model.cores))},observed:g.cpu.observed,total:g.cpu.total),cpu:true)).foregroundStyle((g.cpu.value ?? 0)/Double(max(1,model.cores))>50 ? .orange:Color.primary).frame(width:85,alignment:.trailing)
            Text(metricText(g.memory)).frame(width:100,alignment:.trailing)
            Text(metricText(g.disk,rate:true)).frame(width:100,alignment:.trailing)
            Text(metricText(g.network,rate:true)).frame(width:108,alignment:.trailing)
        }.font(.system(size:12)).monospacedDigit().padding(.horizontal,11).padding(.vertical,model.compact ? 4:8)
         .contentShape(Rectangle()).background(model.selection==g.id ? accent.opacity(0.13):Color.clear)
    }
    private func detail(_ g:Group)->some View{
        VStack(alignment:.leading,spacing:8){
            HStack{Text(g.name).font(.headline);Text(g.pidText).font(.caption).foregroundStyle(.secondary);Spacer();Button{model.selection=nil}label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain)}
            HStack(spacing:9) {
                if let t=AppActions.target(g) {
                    Button("Quit"){model.pendingEnd=PendingEnd(target:t,force:false)}
                    Button("Force Quit",role:.destructive){model.pendingEnd=PendingEnd(target:t,force:true)}.foregroundStyle(.red)
                } else {Text("End task unavailable for this process or protected app").font(.caption).foregroundStyle(.secondary)}
                Spacer()
                if let path=g.appPath {
                    Button(model.rules[path] == nil ? "Set limits":"Edit limits"){model.ruleSheet=RuleSheet(path:path,name:g.name)}
                }
            }
            HStack(spacing:16){
                VStack(alignment:.leading,spacing:3){Text("Disk read / write").font(.caption).foregroundStyle(.secondary);Text("\(metricText(g.diskIn,rate:true))  /  \(metricText(g.diskOut,rate:true))").monospacedDigit()}
                Spacer()
                VStack(alignment:.leading,spacing:3){Text("Received / sent").font(.caption).foregroundStyle(.secondary);Text("\(metricText(g.netIn,rate:true))  /  \(metricText(g.netOut,rate:true))").monospacedDigit()}
                Spacer()
                Text("CPU \(g.cpu.observed)/\(g.cpu.total) • RAM \(g.memory.observed)/\(g.memory.total) sampled").font(.caption).foregroundStyle(.secondary)
            }.font(.subheadline)
        }.padding(11).background(.quaternary.opacity(0.48),in:RoundedRectangle(cornerRadius:10))
    }
    private var performance:some View {
        ScrollView{
            VStack(spacing:12){
                GraphCard(title:"CPU utilization",value:model.hostCPU.map{String(format:"%.1f%%",$0)} ?? "—",samples:model.cpuHistory,color:accent)
                GraphCard(title:"Memory in use (estimated)",value:dataText(model.activeRAM)+" / "+dataText(model.physical),samples:model.memoryHistory,color:.purple)
                HStack{Card(title:"Disk",value:metricText(model.knownDisk,rate:true),note:"Read + write",icon:"internaldrive",color:.orange);Card(title:"Network",value:metricText(model.knownNet,rate:true),note:model.networkStatus,icon:"network",color:.teal)}
                Text("Graphs cover this AppLens session only. Missing samples leave gaps.").font(.caption).foregroundStyle(.secondary)
            }.padding(17)
        }
    }
    private func ruleDescription(_ rule:ResourceRule)->String{
        var parts:[String]=[]
        if let cpu=rule.cpuPercent{parts.append("CPU \(Int(cpu))%")}
        if let ram=rule.memoryMB{parts.append("RAM \(Int(ram)) MiB")}
        return parts.joined(separator:"  ·  ")
    }
    private var limits:some View {
        ScrollView{
            VStack(alignment:.leading,spacing:12){
                Text("CPU & RAM thresholds").font(.title2.bold())
                Text("Select an app in Processes and choose Set limits. Thresholds are stored locally per app bundle. They notify in AppLens, or optionally request a normal quit after three consecutive over-limit samples. They are not hard caps.").font(.callout).foregroundStyle(.secondary)
                if model.rules.isEmpty{Text("No saved thresholds").font(.headline).foregroundStyle(.secondary).frame(maxWidth:.infinity).padding(40)}
                let groups=Collector.groups(model.all.filter{$0.process.uid == al_current_uid()},processMode:false)
                ForEach(model.rules.keys.sorted(),id:\.self){path in
                    if let rule=model.rules[path] {
                        let name=URL(fileURLWithPath:path).deletingPathExtension().lastPathComponent
                        let group=groups.first{$0.appPath==path}
                        HStack{
                            VStack(alignment:.leading,spacing:4){
                                Text(name).font(.headline)
                                Text(ruleDescription(rule)).font(.caption.monospacedDigit())
                                Text(rule.requestQuit ? "Warn + request normal quit":"Warn only").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.above.contains(path){Label("Over threshold",systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)}
                            else if let group {Text(rule.uncertain(cpu:group.cpu,memory:group.memory) ? "Partial / waiting":"Within threshold").font(.caption).foregroundStyle(.secondary)}
                            else{Text("Not running").font(.caption).foregroundStyle(.secondary)}
                            Button("Edit"){model.ruleSheet=RuleSheet(path:path,name:name)}
                            Button(role:.destructive){model.setRule(path,nil)}label:{Image(systemName:"trash")}.buttonStyle(.borderless)
                        }.padding(12).background(.background,in:RoundedRectangle(cornerRadius:10))
                    }
                }
                if !model.feedback.isEmpty {Text(model.feedback).font(.caption).foregroundStyle(.secondary)}
            }.padding(17)
        }
    }
    private var settings:some View{
        ScrollView{
            VStack(alignment:.leading,spacing:15){
                Text("Settings").font(.title.bold())
                VStack(alignment:.leading,spacing:12){
                    Text("Sampling").font(.headline)
                    Picker("Refresh interval",selection:$model.interval){Text("2 seconds").tag(2.0);Text("3 seconds").tag(3.0);Text("5 seconds").tag(5.0);Text("10 seconds").tag(10.0)}.pickerStyle(.segmented)
                    Toggle("Sample network activity",isOn:$model.networkEnabled).toggleStyle(.switch)
                    Text("Reads macOS per-process nettop summaries in short 1-second samples. No endpoints, payloads, or address lookups. No administrator prompt.").font(.caption).foregroundStyle(.secondary)
                }.padding(14).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:12))
                VStack(alignment:.leading,spacing:12){
                    Text("Display").font(.headline)
                    Toggle("Include system processes",isOn:$model.includeSystem).toggleStyle(.switch)
                    Toggle("Show process ID / count",isOn:$model.showPID).toggleStyle(.switch)
                    Toggle("Compact rows",isOn:$model.compact).toggleStyle(.switch)
                    Text("Some protected processes cannot expose usage. Unknown metrics are shown as a dash, not zero.").font(.caption).foregroundStyle(.secondary)
                    Button("Restore defaults"){model.includeSystem=false;model.networkEnabled=true;model.interval=3;model.scope = .apps;model.sort = .cpu;model.descending=true;model.compact=false;model.showPID=true}
                }.frame(maxWidth:.infinity,alignment:.leading).padding(14).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:12))
                Text("Privacy").font(.headline)
                Text("No internet requests, process arguments, command lines, connection endpoints, serial numbers, or uploaded data are collected. CSV is copied only when you click Copy CSV. Running app bundle paths are used locally for grouping; the CSV contains names and measurements only.").foregroundStyle(.secondary).font(.callout)
                Text("AppLens 0.2.0 • Native macOS • Local only • MIT").font(.caption2).foregroundStyle(.secondary)
            }.padding(20).frame(maxWidth:660,alignment:.leading).frame(maxWidth:.infinity,alignment:.center)
        }
    }
}
@MainActor final class AppDelegate:NSObject,NSApplicationDelegate{
    private var window:NSWindow?
    private var model:MonitorModel?
    func applicationDidFinishLaunching(_ note:Notification){
        let m=MonitorModel();model=m
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:860,height:650),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        let hosting=NSHostingController(rootView:LensView(model:m)); hosting.sizingOptions=[];window.contentViewController=hosting;window.title="AppLens";window.contentMinSize=NSSize(width:720,height:510);window.setContentSize(NSSize(width:860,height:650));window.isReleasedWhenClosed=false;window.center();self.window=window
        window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
        if CommandLine.arguments.contains("--ui-smoke-test"){
            let originalScope=m.scope
            let originalPage=m.page
            func capture(_ name:String){
                guard let path=ProcessInfo.processInfo.environment["APPLENS_QA_DIR"],
                      let view=window.contentView else{return}
                view.layoutSubtreeIfNeeded()
                guard let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds) else{return}
                view.cacheDisplay(in:view.bounds,to:rep)
                if let data=rep.representation(using:.png,properties:[:]){
                    try? data.write(to:URL(fileURLWithPath:path).appendingPathComponent(name),options:.atomic)
                }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+5){
                guard window.isVisible,!m.all.isEmpty,m.all.contains(where:{$0.memory != nil}),m.all.contains(where:{$0.cpu != nil}) else{
                    fputs("AppLens smoke test failed: missing window or live samples.\n",stderr);exit(1)
                }
                m.scope = .apps
                DispatchQueue.main.asyncAfter(deadline:.now()+0.6){
                    capture("dashboard.png");m.showingSettings=true
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.6){
                        capture("settings.png");m.showingSettings=false;m.scope = .processes;m.query="AppLens"
                        let found=m.filtered
                        guard !found.isEmpty,found.allSatisfy({$0.name.localizedCaseInsensitiveContains("AppLens") || $0.members.contains(where:{$0.process.name.localizedCaseInsensitiveContains("AppLens")})}) else{exit(1)}
                        m.selection=found.first?.id
                        guard let selected=m.selected,AppActions.target(selected)==nil else{exit(1)}
                        let testPath="/Applications/AppLens-QA-Uninstalled.app", oldRule=m.rules[testPath]
                        m.setRule(testPath,ResourceRule(cpuPercent:25,memoryMB:512))
                        guard m.rules[testPath]?.cpuPercent==25 else{exit(1)}
                        m.page = .limits
                        guard m.page == .limits else{exit(1)}
                        m.setRule(testPath,oldRule)
                        m.page = .performance
                        guard !m.cpuHistory.isEmpty,!m.memoryHistory.isEmpty else{exit(1)}
                        m.page=originalPage
                        m.selection=nil;m.query="";m.scope=originalScope
                        let previousSort=m.sort,previousDescending=m.descending
                        m.sort = .memory;m.descending=true
                        let values=m.filtered.compactMap{$0.memory.value}
                        guard zip(values,values.dropFirst()).allSatisfy({$0 >= $1}) else{exit(1)}
                        m.sort=previousSort;m.descending=previousDescending
                        let previousNetwork=m.networkEnabled
                        m.networkEnabled=false
                        guard m.networkStatus=="Network off",m.all.allSatisfy({$0.network.total==nil}) else{exit(1)}
                        m.networkEnabled=previousNetwork
                        m.paused=true
                        let frozen=m.updated
                        DispatchQueue.main.asyncAfter(deadline:.now()+m.interval+0.5){
                            guard m.updated==frozen else{exit(1)}
                            m.paused=false
                            DispatchQueue.main.asyncAfter(deadline:.now()+m.interval+0.5){
                                guard m.updated != frozen else{exit(1)}
                                print("AppLens UI smoke test: window, live CPU/RAM, settings, search, detail, sorting, network toggle, pause/resume, rule save/remove, self-protection and performance passed.")
                                fflush(stdout);NSApplication.shared.terminate(nil)
                            }
                        }
                    }
                }
            }
        }
    }
    func applicationShouldHandleReopen(_ application:NSApplication,hasVisibleWindows:Bool)->Bool{window?.makeKeyAndOrderFront(nil);return true}
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{true}
}
if CommandLine.arguments.contains("--self-test"){SelfTests.run();exit(0)}
if CommandLine.arguments.contains("--diagnose"){
    let a=Collector.read();Thread.sleep(forTimeInterval:1.05);let b=Collector.read();let usage=Collector.usage(new:b,old:a)
    let ids=Dictionary(b.processes.map{($0.pid,$0.started)},uniquingKeysWith:{_,new in new})
    let net=NetworkSampler.read(identity:ids)
    // Aggregate counts only, intentionally omit process names and paths.
    let d:[String:Any]=["processes":usage.count,"cpuSamples":usage.filter{$0.cpu != nil}.count,"memorySamples":usage.filter{$0.memory != nil}.count,"diskSamples":usage.filter{$0.disk.total != nil}.count,"networkAvailable":net.available,"networkSampleCount":net.rates.count,"hostCPU":Collector.hostCPU(new:b.cpu,old:a.cpu) as Any? ?? NSNull(),"activeRAMBytes":b.activeRAM as Any? ?? NSNull(),"installedRAMBytes":ProcessInfo.processInfo.physicalMemory]
    let bytes=try JSONSerialization.data(withJSONObject:d,options:[.prettyPrinted,.sortedKeys]);print(String(data:bytes,encoding:.utf8) ?? "{}");exit(b.error ? 1:0)
}
MainActor.assumeIsolated {
    let app=NSApplication.shared;app.setActivationPolicy(.regular)
    let delegate=AppDelegate();app.delegate=delegate;withExtendedLifetime(delegate){app.run()}
}
