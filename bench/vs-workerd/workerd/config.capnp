using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    (name = "main", worker = .counterWorker),
    (name = "do-storage", disk = (path = ".", writable = true)),
  ],

  sockets = [
    (
      name = "http",
      address = "127.0.0.1:18799",
      http = (),
      service = "main",
    ),
  ],
);

const counterWorker :Workerd.Worker = (
  modules = [
    (name = "counter.js", esModule = embed "counter.js"),
  ],
  compatibilityDate = "2025-01-01",
  durableObjectNamespaces = [
    (
      className = "Counter",
      uniqueKey = "eggs-bench-counter",
      enableSql = true,
    ),
  ],
  durableObjectStorage = (
    localDisk = "do-storage",
  ),
  bindings = [
    (name = "COUNTER", durableObjectNamespace = "Counter"),
  ],
);
