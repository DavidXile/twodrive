use anyhow::{Context, ensure};
use std::path::Path;
use windows::{
    Win32::{
        System::Com::{
            CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx,
            CoUninitialize, IPersistFile,
        },
        UI::Shell::{IShellLinkW, ShellLink},
    },
    core::{HSTRING, Interface},
};

struct Apartment;

impl Drop for Apartment {
    fn drop(&mut self) {
        // SAFETY: created only after successful initialization on this thread.
        unsafe { CoUninitialize() };
    }
}

pub(super) fn save(path: &Path, launcher: &Path, state: &Path) -> anyhow::Result<()> {
    let launcher = std::path::absolute(launcher)?;
    let directory = launcher.parent().context("launcher has no parent")?;
    let state = std::path::absolute(state)?;
    let state = state.to_str().context("invalid state path")?;
    ensure!(!state.contains(['\n', '\r', '"']), "unsupported state path");
    // A trailing backslash would escape the closing command-line quote.
    let suffix = if state.ends_with('\\') { "." } else { "" };
    let args = format!("--background --state \"{state}{suffix}\"");
    // SAFETY: COM objects stay on the calling thread, with owned, NUL-terminated
    // input strings. They are dropped before the apartment guard on all exits.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let _apartment = Apartment;
        let shortcut: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        shortcut.SetPath(&HSTRING::from(launcher.as_path()))?;
        shortcut.SetWorkingDirectory(&HSTRING::from(directory))?;
        shortcut.SetArguments(&HSTRING::from(args))?;
        let file: IPersistFile = shortcut.cast()?;
        file.Save(&HSTRING::from(path), true)?;
    }
    Ok(())
}
