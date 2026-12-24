import * as vscode from "vscode";
import { LSPErrorCodes, ResponseError } from "vscode-languageclient/node";

const offeredAfterMs = 1000;

/** Waits for a command's answer; once it has run for a second, a notification with a button to cancel it names it. Gives `undefined` for a cancelled command. */
export async function cancellable<T>(title: string, send: (token: vscode.CancellationToken) => Promise<T>): Promise<T | undefined> {
  const cancellation = new vscode.CancellationTokenSource();
  const answer = send(cancellation.token);
  const offer = setTimeout(() => {
    void vscode.window.withProgress({ location: vscode.ProgressLocation.Notification, title: `Agda: running ${title}…`, cancellable: true }, (_progress, token) => {
      token.onCancellationRequested(() => cancellation.cancel());
      return answer.then(
        () => undefined,
        () => undefined,
      );
    });
  }, offeredAfterMs);
  try {
    return await answer;
  } catch (e) {
    if (!(e instanceof ResponseError) || e.code !== LSPErrorCodes.RequestCancelled) throw e;
    void vscode.window.setStatusBarMessage(`Agda: ${title} cancelled`, 4000);
    return undefined;
  } finally {
    clearTimeout(offer);
    cancellation.dispose();
  }
}
