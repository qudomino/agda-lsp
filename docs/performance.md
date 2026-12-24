# Performance

This page compares agda-lsp with Agda's Emacs mode on one large file, the module
`Data.List.Properties` of the standard library 2.4.1, which has 1,752 lines. Both
used the same build of Agda 2.9.0.

| | agda-lsp | Emacs mode |
|---|---|---|
| Opening the file | 1.3 s | 1.4 s |
| First edit after opening | 2.1 s | 2.2 s |
| Later edit at the end | 1.1 s | 1.3 s |
| Later edit in the middle | 1.4 s | 1.6 s |
| Later edit near the top | 2.1 s | 2.1 s |
| Showing a goal and its context | 1 ms | 12 ms |

Agda reuses its work on the declarations before an edit, so an edit takes longer the
nearer it is to the top of the file.

## Method

- Each edit adds or changes a small definition. Its time runs from the edit until the
  errors, goals and colours have arrived.
- The times of agda-lsp include the 0.3 seconds that it waits for further edits before
  it shows results, which the setting `debounce` changes.
- The times of the Emacs mode start at the command that loads the file. They leave out
  the time to press `C-c C-l`, which agda-lsp does not need.
- The file had been checked before, so its interface file and those of its imports
  existed.
- The figures are medians on an Apple M1 with 16 GB of memory and Emacs 30.2. The two
  programs took turns. There were about 20 later edits at the end and in the middle,
  but only 4 near the top. A few edits took up to a second longer than the median.

Another file or machine will give other times. To show results soon after you pause,
agda-lsp checks the file at each edit, which uses more of the processor than a check on
demand. Turn off `checkWhileTyping` to check only after a pause.
