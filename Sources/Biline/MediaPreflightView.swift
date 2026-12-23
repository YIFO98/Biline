import SwiftUI
import BilineCore

struct SourceCheckRow: View {
    let report: MediaInspection

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Label(report.summary, systemImage:report.canBurn ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.system(size:12,weight:.medium))
                .foregroundStyle(report.canBurn ? BilineTheme.textSecondary : BilineTheme.red)
                .lineLimit(2)
            if let issue = report.videoIssue ?? report.audioIssue {
                Text(issue).foregroundStyle(BilineTheme.red)
            } else if report.signal.requiresSDRConsent {
                Text(report.signal.disclosure).foregroundStyle(BilineTheme.warmGold)
            } else {
                Text("首帧可读" + (report.audioChannels == nil ? " · 无音轨" : " · 音频样本可读") + " · 输出 SDR Rec.709")
                    .foregroundStyle(BilineTheme.textSecondary)
            }
        }
        .font(.system(size:11.5))
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct ExportSourceCheck: View {
    @EnvironmentObject private var state: AppState
    @Binding var accepted: Bool

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                if let report = state.inspection {
                    SourceCheckRow(report:report)
                } else if let issue = state.inspectionError {
                    Text(issue).foregroundStyle(BilineTheme.red)
                } else {
                    ProgressView().controlSize(.small)
                    Text("正在本机试读首帧和音轨…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("重新预检") {
                    accepted = false
                    state.inspectSource()
                }.controlSize(.small)
            }
            if let report = state.inspection, report.canBurn, report.signal.requiresSDRConsent {
                Toggle("我确认本次输出为 SDR Rec.709，接受色彩或精度变化",isOn:$accepted)
                    .toggleStyle(.checkbox)
                    .font(.system(size:12,weight:.medium))
            }
        }
        .padding(10)
        .background(BilineTheme.cardBg,in:RoundedRectangle(cornerRadius:9))
    }
}
