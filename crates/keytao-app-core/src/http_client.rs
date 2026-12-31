use reqwest::{Client, ClientBuilder};
use std::{
    collections::{HashMap, hash_map::Entry},
    sync::{LazyLock, Mutex, PoisonError},
    time::Duration,
};

#[derive(Eq, Hash, PartialEq)]
pub(crate) enum ClientProfile {
    App {
        version: String,
        follow_redirects: bool,
    },
    Cdn {
        timeout: Duration,
    },
    CloudStorage,
    CodeSuggest,
    Learning,
}

pub(crate) fn cached_client(
    profile: ClientProfile,
    builder: impl FnOnce() -> ClientBuilder,
) -> Result<Client, String> {
    static CLIENTS: LazyLock<Mutex<HashMap<ClientProfile, Client>>> = LazyLock::new(Mutex::default);
    let mut clients = CLIENTS.lock().unwrap_or_else(PoisonError::into_inner);
    match clients.entry(profile) {
        Entry::Occupied(entry) => Ok(entry.get().clone()),
        Entry::Vacant(entry) => {
            let builder = builder();
            #[cfg(test)]
            let builder = builder.no_proxy().dns_resolver(std::sync::Arc::new(NoHosts));
            let client = builder.build().map_err(|error| error.to_string())?;
            Ok(entry.insert(client).clone())
        }
    }
}

/// Hosts that a test tried to reach. Loopback fixtures use IP addresses, which are not looked up.
#[cfg(test)]
pub(crate) static CONTACTED_HOSTS: Mutex<Vec<String>> = Mutex::new(Vec::new());

/// Ignored live tests may reach the public CDN; every other host name fails.
#[cfg(test)]
struct NoHosts;

#[cfg(test)]
impl reqwest::dns::Resolve for NoHosts {
    fn resolve(&self, name: reqwest::dns::Name) -> reqwest::dns::Resolving {
        CONTACTED_HOSTS
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(name.as_str().to_owned());
        if name.as_str() == "dl.keytao.rea.ink" {
            return Box::pin(async {
                let found = tokio::net::lookup_host(("dl.keytao.rea.ink", 443)).await?;
                Ok(Box::new(found.collect::<Vec<_>>().into_iter()) as reqwest::dns::Addrs)
            });
        }
        Box::pin(async { Err("tests must not contact other hosts".into()) })
    }
}
