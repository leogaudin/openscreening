//! Keys in files that only their owner can read. Servers have no keychain.

use openscreening::Result;
use openscreening::library::Secrets;
use std::collections::HashMap;
use std::fs::{self, DirBuilder, OpenOptions, Permissions};
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Files to download lie in the library as they are. So a new folder is closed to the other users of a server.
pub fn private_folder(folder: &Path) -> Result<()> {
    Ok(DirBuilder::new().recursive(true).mode(0o700).create(folder)?)
}

#[derive(Clone)]
pub struct Files(PathBuf);

impl Files {
    pub fn new(folder: PathBuf) -> Result<Self> {
        private_folder(&folder)?;
        fs::set_permissions(&folder, Permissions::from_mode(0o700))?;
        Ok(Self(folder))
    }
}

impl Secrets for Files {
    fn save(&self, name: &str, data: &[u8]) -> Result<()> {
        let new = self.0.join(format!(".{name}.new"));
        let _ = fs::remove_file(&new);
        OpenOptions::new().write(true).create_new(true).mode(0o600).open(&new)?.write_all(data)?;
        Ok(fs::rename(new, self.0.join(name))?)
    }
    fn load(&self, name: &str) -> Option<Vec<u8>> {
        fs::read(self.0.join(name)).ok()
    }
    fn remove(&self, name: &str) {
        let _ = fs::remove_file(self.0.join(name));
    }
}

/// Forgets everything when the program ends.
#[derive(Default)]
pub struct ShortMemory(Mutex<HashMap<String, Vec<u8>>>);

impl Secrets for ShortMemory {
    fn save(&self, name: &str, data: &[u8]) -> Result<()> {
        self.0.lock().unwrap().insert(name.into(), data.into());
        Ok(())
    }
    fn load(&self, name: &str) -> Option<Vec<u8>> {
        self.0.lock().unwrap().get(name).cloned()
    }
    fn remove(&self, name: &str) {
        self.0.lock().unwrap().remove(name);
    }
}
