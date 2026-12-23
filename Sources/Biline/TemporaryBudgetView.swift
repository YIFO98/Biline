#if BILINE_OFFLINE_TESTS
import SwiftUI
import BilineCore

/// Only linked into the offline build. Separate windows share one temporary
/// file but have independent connections. No HTTP or key store is involved.
@MainActor
final class TrialBudgetWindow: ObservableObject {
    private static let shared = try? BudgetTrial(limitMicros:100_000)
    private static let notice = Notification.Name("Biline.Offline.TrialChanged")
    private let ledger: TrialLedger?
    private let trial: BudgetTrial?
    @Published private(set) var balance: TrialBalance?
    @Published private(set) var rows: [TrialEntry] = []
    @Published private(set) var message = "先运行工程 A，在另一个窗口同时运行 B，查看预留和余额。"
    @Published private(set) var running = false

    init(trial: BudgetTrial? = nil) {
        self.trial = trial ?? Self.shared
        ledger = try? self.trial?.connect()
        reload()
    }

    func reload() {
        do {
            guard let ledger else { throw TrialError.database }
            balance = try ledger.balance()
            rows = try ledger.entries()
        } catch { message = error.localizedDescription }
    }

    private func announce() {
        reload()
        NotificationCenter.default.post(name: Self.notice, object: nil)
    }

    static var changes: NotificationCenter.Publisher { NotificationCenter.default.publisher(for: notice) }

    static func money(_ value: Int64) -> String {
        String(format: "$%.4f", Double(value) / 1_000_000)
    }

    func resolve(_ row: TrialEntry, paid: Bool) {
        guard let ledger else { return }
        do {
            try ledger.reconcile(row.id, verifiedChargeMicros: paid ? row.estimate : 0)
            message = paid ? "已记录模拟扣费，没有结果。需要重新请求时请单独确认。" : "已核实未扣费，额度已释放。可从断点继续。"
        } catch { message = error.localizedDescription }
        announce()
    }

    func run(project: String, loseSecond: Bool = false, retry: UUID? = nil,
             delay: UInt64 = 1_000_000_000) async {
        guard !running, let ledger else { return }
        running = true
        defer { running = false; announce() }
        do {
            let amounts: [Int64] = project == "A" ? [40_000, 20_000] : [70_000]
            var reused = 0
            for (index, amount) in amounts.enumerated() {
                let label = "工程 \(project) · 第 \(index + 1) 块"
                let req = try TrialRequest(operation:"mock", label:label, fingerprint:"demo-v1-\(project)-\(index)",
                                           estimateMicros:amount)
                let previous = try ledger.entries().first { $0.key == req.key && $0.phase != .released }
                if previous?.phase == .complete { reused += 1 }
                let explicitRetry = previous?.id == retry ? retry : nil
                let result = try await ledger.simulate(req, retrying:explicitRetry) { [weak self] in
                    await self?.notifyReservation(label)
                    if delay > 0 { try await Task.sleep(nanoseconds:delay) }
                    if loseSecond && index == 1 { return .lostReceipt }
                    return .completed(data:Data("已核验 \(label)".utf8), actualMicros:amount)
                }
                guard result != nil else { throw TrialError.invalid }
                announce()
            }
            message = "工程 \(project) 已完成，复用 \(reused) 块，新增模拟请求 \(amounts.count - reused) 次。"
        } catch { message = error.localizedDescription }
    }

    private func notifyReservation(_ label: String) {
        message = "\(label) 已预留，正在模拟发送…"
        announce()
    }

    var unresolved: TrialEntry? {
        var seen: Set<String> = []
        return rows.first { row in
            row.phase != .released && seen.insert(row.key).inserted
                && (row.phase == .unknown || row.phase == .paidWithoutResult)
        }
    }
}

struct TemporaryBudgetView: View {
    @StateObject private var model = TrialBudgetWindow()
    @Environment(\.dismiss) private var dismiss
    @State private var confirmation: TrialEntry?
    @State private var activeRun: Task<Void, Never>?

    var body: some View {
        VStack(alignment:.leading, spacing:15) {
            HStack {
                Text("跨窗预算演练").font(.title2.weight(.semibold))
                Spacer()
                Text("模拟金额 · 不联网").foregroundStyle(.secondary)
                Button("关闭") { dismiss() }
            }
            Text("两个窗口共用 $0.10 模拟额度。A 分两块预留 $0.04、$0.02，B 需要 $0.07。退出应用后开启新演练。")
                .foregroundStyle(.secondary)
            if let b = model.balance {
                HStack(spacing:26) {
                    value("已记录", b.spent)
                    value("预留中", b.held)
                    value("可用", b.available)
                }
                .padding(12).frame(maxWidth:.infinity,alignment:.leading)
                .background(.quaternary,in:RoundedRectangle(cornerRadius:10))
            }
            HStack {
                Button("A · 第二块丢回执") { start("A", lost:true) }
                Button("A · 继续") { start("A") }
                Button("B · 申请额度") { start("B") }
                Spacer()
                Button("刷新") { model.reload() }
            }.disabled(model.running)
            Text(model.message).fixedSize(horizontal:false,vertical:true)
            if let row = model.unresolved {
                HStack {
                    Text(row.label).fontWeight(.medium)
                    Spacer()
                    Button(row.phase == .unknown ? "核对模拟回执…" : "确认另付一次…") { confirmation = row }
                        .disabled(model.running)
                }
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:9) {
                    ForEach(model.rows) { item in
                        HStack {
                            Text(item.label)
                            Spacer()
                            Text(status(item.phase))
                            Text(TrialBudgetWindow.money(item.phase == .complete || item.phase == .paidWithoutResult
                                                         ? item.actual : (item.phase == .released ? 0 : item.estimate)))
                                .monospacedDigit().frame(minWidth:86,alignment:.trailing)
                        }
                        Divider()
                    }
                }
            }.frame(height:150)
        }
        .padding(22).frame(width:610)
        .onReceive(TrialBudgetWindow.changes) { _ in model.reload() }
        .alert("核对模拟回执", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { row in
            if row.phase == .unknown {
                Button("确认已扣 \(TrialBudgetWindow.money(row.estimate))") { model.resolve(row, paid:true) }
                Button("确认未扣费") { model.resolve(row, paid:false) }
            } else {
                Button("确认重新请求", role:.destructive) {
                    start(row.label.hasPrefix("工程 B") ? "B" : "A", retry:row.id)
                }
            }
            Button("暂不处理", role:.cancel) {}
        } message: { row in
            Text(row.phase == .unknown
                 ? "\(row.label) 没有回执。未确定时请保留预留额度。"
                 : "\(row.label) 已扣费但没有可用结果，重新请求会另占一笔模拟预算。")
        }
        .onDisappear { activeRun?.cancel() }
    }

    private func start(_ id: String, lost: Bool = false, retry: UUID? = nil) {
        activeRun = Task { await model.run(project:id, loseSecond:lost, retry:retry) }
    }

    private func value(_ name: String,_ cost: Int64) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(TrialBudgetWindow.money(cost)).font(.title3.monospacedDigit())
        }
    }

    private func status(_ phase: TrialEntry.Phase) -> String {
        switch phase {
        case .held: return "预留"
        case .sent: return "已发出"
        case .unknown: return "待核实"
        case .released: return "已释放"
        case .complete: return "结果已保存"
        case .paidWithoutResult: return "已扣费 · 无结果"
        }
    }
}
#endif
