# The same relay, but the outside world is this computer: tests bring their own Stripe.
using Workerd = import "/workerd/workerd.capnp";
using Relay = import "../relay.capnp";

const config :Workerd.Config = (
  services = [
    (name = "relay", worker = Relay.relay),
    (name = "data", disk = (path = "data", writable = true)),
    (name = "internet", network = (allow = ["local"])),
  ],
  sockets = [(name = "http", address = "*:8080", http = (forwardedProtoHeader = "X-Forwarded-Proto"), service = "relay")],
);
