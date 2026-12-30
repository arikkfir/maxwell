# The relay

The server at `mcp.getmaxwell.app`, through which agents reach the messages on their owner's Mac ([design](../docs/maxwell/designs/relay.mdx)).

## Testing

The tests make databases of their own in a PostgreSQL 18, by default the one at `127.0.0.1:5432` that takes `postgres` without a password. `MAXWELL_RELAY_TEST_DATABASE_URL` names another.

```sh
docker run -d --rm --name maxwell-relay-test -p 127.0.0.1:5432:5432 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:18.6-alpine
cd relay
go test -race ./...
golangci-lint run ./...
```

`go generate ./...` writes the server of [`api/openapi.yaml`](api/openapi.yaml) and the queries of [`internal/database/queries.sql`](internal/database/queries.sql) again. Job `relay` fails when that changes anything.

## Running

It reads its configuration from the variables of `config` in [`main.go`](main.go), and [`deploy/`](deploy) runs it in the hub's cluster.
