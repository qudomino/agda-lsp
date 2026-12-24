import * as vscode from "vscode";
import { LSPErrorCodes, ResponseError } from "vscode-languageclient/node";

const offeredAfterMs = 1000;

/** Waits for a command's answer. Once it has run for a second, calls `onOffer` and names it in a notification with a button to cancel it. Gives `undefined` for a cancelled command. */
export async function cancellable<T>(title: string, send: (token: vscode.CancellationToken) => Promise<T>, onOffer: () => void): Promise<T | undefined> {
  const cancellation = new vscode.CancellationTokenSource();
  const answer = send(cancellation.token);
  const offer = setTimeout(() => {
    onOffer();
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
