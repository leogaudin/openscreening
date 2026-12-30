//! Keeps `screening serve` running on Linux, also after a restart of the computer, with systemd.

use crate::{Failure, done, home, keys, library, relay, say, setting};
use openscreening::library::{Place, Secrets};
use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, IsTerminal, Write, stderr, stdin};
use std::net::UdpSocket;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;

const NAME: &str = "openscreening";
const UNIT: &str = "/etc/systemd/system/openscreening.service";
/// What the settings file may hold. Where that file is can't be in it.
const SETTINGS: [&str; 14] = [
    "PASSWORD",
    "FILMS",
    "ADDRESS",
    "PORT",
    "RELAY_URL",
    "RELAY_KEY",
    "RELAY_SECRET",
    "S3_ENDPOINT",
    "S3_REGION",
    "S3_BUCKET",
    "S3_ACCESS_KEY",
    "S3_SECRET_KEY",
    "S3_SESSION_TOKEN",
    "PUBLIC_URL",
];

// ---- The settings file

fn file() -> Result<PathBuf, Failure> {
    Ok(home()?.join("settings"))
}

fn parse(text: &str) -> BTreeMap<String, String> {
    let lines = text.lines().map(str::trim).filter(|line| !line.starts_with('#'));
    lines.filter_map(|line| line.split_once('=')).map(|(name, value)| (name.trim().into(), value.trim().into())).collect()
}

/// A setting from the file. The service and every command read the same one, so that all of them make the same links.
pub fn kept(name: &str) -> Option<String> {
    static KEPT: OnceLock<BTreeMap<String, String>> = OnceLock::new();
    if !SETTINGS.contains(&name) {
        return None;
    }
    let read = || file().ok().and_then(|file| fs::read_to_string(file).ok()).map(|text| parse(&text)).unwrap_or_default();
    KEPT.get_or_init(read).get(name).filter(|value| !value.is_empty()).cloned()
}

fn keep(settings: &BTreeMap<&str, String>) -> Result<PathBuf, Failure> {
    let path = file()?;
    fs::create_dir_all(home()?)?;
    let lines: String = settings.iter().map(|(name, value)| format!("{name}={value}\n")).collect();
    let new = path.with_extension("new");
    let mut out = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&new)?;
    out.set_permissions(fs::Permissions::from_mode(0o600))?;
    out.write_all(format!("# After a change: sudo systemctl restart {NAME}\n{lines}").as_bytes())?;
    fs::rename(new, &path)?;
    Ok(path)
}

// ---- The service

fn unit(user: &str, program: &Path, home: &Path) -> Result<String, Failure> {
    let quoted = |path: &Path| -> Result<String, Failure> {
        let text = path.to_str().filter(|text| !text.contains(['"', '\\', '\n'])).ok_or("this path has characters that systemd can't use")?;
        // Both have a meaning there.
        Ok(text.replace('%', "%%").replace('$', "$$"))
    };
    let (program, home) = (quoted(program)?, quoted(home)?);
    Ok(format!(
        "[Unit]\n\
         Description=OpenScreening, shows your films\n\
         Wants=network-online.target\n\
         After=network-online.target\n\
         StartLimitIntervalSec=0\n\
         \n\
         [Service]\n\
         User={user}\n\
         Environment=\"SCREENING_HOME={}\"\n\
         ExecStart=\"{program}\" serve\n\
         Restart=always\n\
         RestartSec=10\n\
         NoNewPrivileges=yes\n\
         PrivateTmp=yes\n\
         ProtectSystem=full\n\
         \n\
         [Install]\n\
         WantedBy=multi-user.target\n",
        home.replace("$$", "$")
    ))
}

fn output(program: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(program).args(args).stderr(Stdio::null()).output().ok()?;
    Some(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

/// Runs a command as the administrator, who may have to type a password.
fn admin(args: &[&str], input: &str) -> Result<(), Failure> {
    let is_root = output("id", &["-u"]).as_deref() == Some("0");
    let args = if is_root { args.to_vec() } else { [&["sudo"], args].concat() };
    let mut command = Command::new(args[0]);
    command.args(&args[1..]).stdout(Stdio::null());
    if !input.is_empty() {
        command.stdin(Stdio::piped());
    }
    let mut child = command.spawn().map_err(|e| format!("{}: {e}", args[0]))?;
    if let Some(mut pipe) = child.stdin.take() {
        pipe.write_all(input.as_bytes())?;
    }
    if child.wait()?.success() { Ok(()) } else { Err(format!("this did not work: {}", args.join(" ")).into()) }
}

fn needs_systemd() -> Result<(), Failure> {
    if Path::new("/run/systemd/system").is_dir() {
        return Ok(());
    }
    Err("this needs Linux with systemd. Everywhere else, let `screening serve` run in your own way".into())
}

fn ask(question: &str, usual: &str) -> Result<String, Failure> {
    if !stdin().is_terminal() {
        return Ok(usual.into());
    }
    eprint!("{question}{}: ", if usual.is_empty() { String::new() } else { format!(" [{usual}]") });
    stderr().flush()?;
    let mut answer = String::new();
    if stdin().lock().read_line(&mut answer)? == 0 {
        return Err("stopped, nothing was changed".into());
    }
    let answer = answer.trim();
    Ok(if answer.is_empty() { usual } else { answer }.into())
}

pub fn install() -> Result<(), Failure> {
    needs_systemd()?;
    let user = output("id", &["-un"]).filter(|user| !user.is_empty()).ok_or("your user has no name")?;
    if user == "root" && std::env::var("SUDO_USER").is_ok_and(|user| user != "root") {
        return Err("run it without sudo: the films belong to you. It asks for your password when it needs it".into());
    }
    if output("ffmpeg", &["-version"]).is_none() {
        return Err("install ffmpeg first: screening converts films with it".into());
    }

    let mut settings: BTreeMap<&str, String> = SETTINGS.into_iter().filter_map(|name| Some((name, setting(name)?))).collect();
    let films = settings.get("FILMS").cloned().or_else(|| setting("HOME")).unwrap_or_default();
    let films = loop {
        let folder = ask("Folder with your films", &films)?;
        match fs::canonicalize(&folder) {
            Ok(path) if path.is_dir() => break path.to_str().ok_or("this folder has a name that can't be written down")?.to_owned(),
            _ if stdin().is_terminal() => eprintln!("There is no folder {folder}."),
            _ => return Err(format!("there is no folder {folder}").into()),
        }
    };
    settings.insert("FILMS", films);
    let made = openscreening::relay::new_secret()[..16].to_owned();
    let password = loop {
        let (question, usual) = match settings.get("PASSWORD") {
            Some(_) => ("Password for your page, Enter to keep it", ""),
            None => ("Password for your page, Enter to get one", ""),
        };
        let answer = ask(question, usual)?;
        let answer = if answer.is_empty() { settings.get("PASSWORD").unwrap_or(&made).clone() } else { answer };
        if answer.chars().count() >= 8 {
            break answer;
        }
        if !stdin().is_terminal() {
            return Err("PASSWORD needs 8 characters or more".into());
        }
        eprintln!("8 characters or more: whoever knows it can remove your films.");
    };
    let is_new = password == made;
    settings.insert("PASSWORD", password);
    let path = keep(&settings)?;

    let program = std::env::current_exe()?;
    admin(&["tee", UNIT], &unit(&user, &program, &home()?.canonicalize()?)?)?;
    admin(&["systemctl", "daemon-reload"], "")?;
    admin(&["systemctl", "enable", "--quiet", NAME], "")?;
    admin(&["systemctl", "restart", NAME], "")?;
    // One that can't start ends right away, for example because another program has the port.
    std::thread::sleep(std::time::Duration::from_secs(2));
    if !is_active() {
        return Err(format!("it was set up, but does not run. See why: journalctl -u {NAME} -n 20").into());
    }
    done("OpenScreening runs now, and starts with this computer.");
    say(format!("Your page:  {}", page(&settings)))?;
    if is_new {
        say(format!("Password:   {made}"))?;
    }
    say(format!("Settings:   {}", path.display()))
}

pub fn uninstall() -> Result<(), Failure> {
    needs_systemd()?;
    if !Path::new(UNIT).exists() {
        return Err("it isn't set up on this computer".into());
    }
    admin(&["systemctl", "disable", "--now", NAME], "")?;
    admin(&["rm", UNIT], "")?;
    admin(&["systemctl", "daemon-reload"], "")?;
    done(&format!("OpenScreening doesn't run any more. Your films are still in {}", home()?.display()));
    Ok(())
}

fn is_active() -> bool {
    output("systemctl", &["is-active", NAME]).as_deref() == Some("active")
}

/// The owner's page, as other computers at home reach it.
fn page(settings: &BTreeMap<&str, String>) -> String {
    if let Some(address) = settings.get("ADDRESS") {
        return address.clone();
    }
    // This sends nothing. It only finds the address that this computer would use.
    let own = UdpSocket::bind("0.0.0.0:0").and_then(|socket| socket.connect("192.0.2.1:9").and_then(|()| socket.local_addr()));
    let host = own.map_or("localhost".into(), |own| own.ip().to_string());
    format!("http://{host}:{}", settings.get("PORT").map_or("8000", |port| port))
}

pub fn status() -> Result<(), Failure> {
    let line = |name: &str, value: String| say(format!("{:<10}{value}", format!("{name}:")));
    let service = match (Path::new(UNIT).exists(), is_active()) {
        (true, true) => format!("runs since {}", output("systemctl", &["show", NAME, "-P", "ActiveEnterTimestamp"]).unwrap_or_default()),
        (true, false) => format!("does not run. See why: journalctl -u {NAME} -n 20"),
        _ => "not set up. `screening install` keeps it running, also after a restart".into(),
    };
    line("Service", service)?;
    if setting("PASSWORD").is_some() {
        line("Page", page(&SETTINGS.into_iter().filter_map(|name| Some((name, setting(name)?))).collect()))?;
    }
    let films = library()?.films();
    let here = films.iter().filter(|film| film.place == Place::Here).count();
    let size = films.iter().filter(|film| film.place == Place::Here).map(|film| film.bytes as f64 / 1e9).fold(0., |all, size| all + size);
    line(
        "Films",
        format!(
            "{here} on this computer, {size:.1} GB{}",
            if films.len() > here { format!(", {} in your storage", films.len() - here) } else { String::new() }
        ),
    )?;
    let queue = keys()?.load("queue").and_then(|data| serde_json::from_slice::<serde_json::Value>(&data).ok()).unwrap_or_default();
    let jobs: Vec<_> = queue.as_array().into_iter().flatten().collect();
    let waiting: Vec<_> = jobs.iter().filter(|job| job["why"].is_null()).filter_map(|job| job["wish"]["title"].as_str()).collect();
    if let Some(first) = waiting.first() {
        line("Converts", if waiting.len() > 1 { format!("{first}, then {} more", waiting.len() - 1) } else { (*first).to_owned() })?;
    }
    for job in jobs.iter().filter(|job| !job["why"].is_null()) {
        line("Failed", format!("{}: {}", job["wish"]["title"].as_str().unwrap_or(""), job["why"].as_str().unwrap_or("")))?;
    }
    if let Some(address) = setting("ADDRESS") {
        return line("Viewers", format!("straight from here, at {address}"));
    }
    let relay = relay()?;
    line(
        "Relay",
        match relay.account() {
            Ok(account) => match (&account.blocked, account.left) {
                (Some(why), _) => format!("{} has blocked this account: {why}", relay.address),
                (_, Some(left)) => format!("{}, {:.1} GB left to send", relay.address, left as f64 / 1e9),
                _ => format!("{}, no limit", relay.address),
            },
            Err(why) => format!("{}: {why}", relay.address),
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_are_read_like_people_write_them() {
        let read = parse("# a note\n PASSWORD = with = and # inside \nPORT=\nnonsense\n");
        assert_eq!(read["PASSWORD"], "with = and # inside");
        assert_eq!((read["PORT"].as_str(), read.len()), ("", 2));
    }

    #[test]
    fn the_service_gets_whole_paths() {
        let unit = unit("leo", Path::new("/opt/my $tools/screening"), Path::new("/srv/100 % films")).unwrap();
        assert!(unit.contains("ExecStart=\"/opt/my $$tools/screening\" serve\n") && unit.contains("\"SCREENING_HOME=/srv/100 %% films\"\n"));
        assert!(super::unit("leo", Path::new("/a\"b"), Path::new("/")).is_err());
    }
}
