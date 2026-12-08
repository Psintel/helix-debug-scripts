# helix-debug

Make **not typing the path to the debug target** work in Helix, for every language.


| Language | Adapter | Script | What it writes |
|---|---|---|---|
| C# / .NET | netcoredbg | `scripts/dotnet/hx-dotnet-debug.sh` | `[language.debugger]` for `c-sharp` + `launch` templates pointing at your `.dll` |
| Rust | lldb-dap | `scripts/rust/hx-rust-debug.sh` | `[language.debugger]` for `rust` + one `launch <bin>` template per binary |

Both do the same:

1. find and build the project,
2. resolve the **actual** output path (TFM/RID for .NET, workspace/bin/profile/custom
   `CARGO_TARGET_DIR` for Rust),
3. rewrite a marked section in the project-local `.helix/languages.toml`.

Then `Space G l` → pick a template → debug starts.

## Ready to use

Both scripts here are the same working versions that were tested end-to-end (Rust against
lldb-dap 19, .NET against netcoredbg 3.2). Install either one directly:

```bash
install -Dm755 scripts/rust/hx-rust-debug.sh     ~/.local/bin/hx-rust-debug.sh
install -Dm755 scripts/dotnet/hx-dotnet-debug.sh ~/.local/bin/hx-dotnet-debug.sh

# or both behind one command:
mkdir -p ~/.local/share/helix-debug
cp -r scripts dev hx-debug ~/.local/share/helix-debug/
ln -s ~/.local/share/helix-debug/hx-debug ~/.local/bin/hx-debug
```

Then: `hx-debug rust` / `hx-debug dotnet` in a project directory, open `hx`, `Space G l`.

The original `helix-rust/` and `helix-dotnet/` folders in this workspace are kept as-is
