# The relay on a computer of your own, with Cloudflare's open-source runtime: workerd serve relay.capnp
using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    (name = "relay", worker = .relay),
    (name = "data", disk = (path = "data", writable = true)),
    # The relay calls nobody but Stripe, and Stripe only if you sell with it.
    (name = "internet", network = (allow = ["public"], tlsOptions = (trustBrowserCas = true))),
  ],
  sockets = [(name = "http", address = "*:8080", http = (forwardedProtoHeader = "X-Forwarded-Proto"), service = "relay")],
);

const relay :Workerd.Worker = (
  compatibilityDate = "2026-12-01",
  modules = [
    (name = "relay.js", esModule = embed "src/relay.js"),
    (name = "account.js", esModule = embed "src/account.js"),
    (name = "credit.js", esModule = embed "src/credit.js"),
    (name = "messages.js", esModule = embed "src/messages.js"),
    (name = "names.js", esModule = embed "src/names.js"),
    (name = "trouble.js", esModule = embed "src/trouble.js"),
    (name = "shops/apple.js", esModule = embed "src/shops/apple.js"),
    (name = "shops/stripe.js", esModule = embed "src/shops/stripe.js"),
    (name = "shops/apple-root-g3.pem", text = embed "src/shops/apple-root-g3.pem"),
    (name = "player.html", text = embed "src/player.html"),
  ],
  durableObjectNamespaces = [
    (className = "Account", uniqueKey = "openscreening-account", enableSql = true),
    (className = "Till", uniqueKey = "openscreening-till", enableSql = true),
  ],
  durableObjectStorage = (localDisk = "data"),
  bindings = [
    (name = "ACCOUNTS", durableObjectNamespace = "Account"),
    (name = "TILL", durableObjectNamespace = "Till"),
    (name = "OPEN_TO", fromEnvironment = "OPEN_TO"),
    (name = "ACCESS_KEY", fromEnvironment = "ACCESS_KEY"),
    (name = "ADMIN_KEY", fromEnvironment = "ADMIN_KEY"),
    (name = "FREE_GB", fromEnvironment = "FREE_GB"),
    (name = "FREE_GB_A_DAY", fromEnvironment = "FREE_GB_A_DAY"),
    (name = "PATIENCE", fromEnvironment = "PATIENCE"),
    (name = "SHOP", fromEnvironment = "SHOP"),
    (name = "TERMS", fromEnvironment = "TERMS"),
    (name = "PRIVACY", fromEnvironment = "PRIVACY"),
    (name = "APPLE_PRODUCTS", fromEnvironment = "APPLE_PRODUCTS"),
    (name = "APPLE_BUNDLE", fromEnvironment = "APPLE_BUNDLE"),
    (name = "APPLE_SANDBOX", fromEnvironment = "APPLE_SANDBOX"),
    (name = "APPLE_ROOT", fromEnvironment = "APPLE_ROOT"),
    (name = "STRIPE_KEY", fromEnvironment = "STRIPE_KEY"),
    (name = "STRIPE_SECRET", fromEnvironment = "STRIPE_SECRET"),
    (name = "STRIPE_PLANS", fromEnvironment = "STRIPE_PLANS"),
    (name = "STRIPE_ADDRESS", fromEnvironment = "STRIPE_ADDRESS"),
  ],
);
