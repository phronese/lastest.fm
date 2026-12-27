import SwiftUI
import ViewerCore

/// The one way from showing the Python version to scrobbling with the app itself.
struct MoveView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.moved { finished } else { steps }
        }
        .padding(24)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var steps: some View {
        Group {
            Text("Lastest.fm can scrobble by itself. It takes over the ledger of the Python version, so nothing is scrobbled twice. The old folder stays as it is.")
                .fixedSize(horizontal: false, vertical: true)
            step(1, "Stop the Python version") {
                Text("Run these lines in Terminal. Until this is done, both could send the same play.").foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 8) {
                    Text(model.moveStopCommands).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.moveStopCommands, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(QuietButtonStyle()).help("Copy").accessibilityLabel("Copy the commands")
                }
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            }
            step(2, "Check") {
                Text("This works on a copy. It sends nothing.").foregroundStyle(.secondary)
                if let check = model.moveCheck { result(check) }
                HStack(spacing: 8) {
                    Button(model.moveCheck == nil ? "Check" : "Check again", action: model.checkMove).disabled(model.moving)
                    if model.moving { ProgressView().controlSize(.small) }
                }
            }
            step(3, "Move") {
                Text("The app copies the ledger and takes over. After that you sign in to Last.fm in the app.").foregroundStyle(.secondary)
                if let message = model.moveMessage { Note(text: message, warns: true) }
                MainButton(title: "Move", action: model.finishMove)
                    .disabled(model.moving || model.moveCheck?.obstacles.isEmpty != true)
            }
        }
    }

    private func step(_ number: Int, _ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)").font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(Color.accentRedText)
                .frame(width: 24, height: 24)
                .background(Color.accentRed.opacity(0.1), in: Circle())
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                content()
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func result(_ check: PythonMove.Check) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(check.obstacles, id: \.self) { Note(text: $0, warns: true) }
            Text(Words.move(check)).fixedSize(horizontal: false, vertical: true)
            let shown = check.plays.suffix(5)
            ForEach(shown) { play in
                HStack(spacing: 4) {
                    Text(play.title).lineLimit(1)
                    Text(play.artist).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(Words.time(play.ts, now: Date().timeIntervalSince1970, exact: play.exact)).foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.subheadline)
            }
            if check.plays.count > shown.count {
                Text("and \(check.plays.count - shown.count) more").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }

    private var finished: some View {
        Group {
            Label("Lastest.fm has taken over", systemImage: "checkmark.circle.fill").symbolRenderingMode(.hierarchical).font(.title3.weight(.semibold))
            Text(model.native?.username == nil
                ? "It records what you play from now on. Sign in to Last.fm to go on scrobbling. Keep the folder of the Python version, and the file STOPPED in it."
                : model.native?.accountToConfirm != nil
                ? "Confirm your Last.fm account in the settings to go on scrobbling. Keep the folder of the Python version, and the file STOPPED in it."
                : "It scrobbles by itself from now on. Keep the folder of the Python version, and the file STOPPED in it.")
                .fixedSize(horizontal: false, vertical: true)
            MainButton(title: model.native?.username == nil ? "Sign in" : "Open settings", action: model.openAccount)
        }
    }
}
