//! Test-only MCP stdio server whose dispatcher panics, built with the profile
//! that builds it. It proves that the production loop (`Server::serve_io`, the
//! loop `symbrain mcp` and the gateway run through) answers a handler panic with
//! a JSON-RPC internal error instead of dying, which only works when panics
//! unwind. `panic = "abort"` in the joined release profile would end this
//! process on the first `boom`.

use std::io::{stdin, stdout};
use std::process::ExitCode;

use serde_json::{Value, json};
use symbrain_mcp::{DispatchContext, DispatchError, Dispatcher, Request, Response, Server};

struct Panicking;

impl Dispatcher for Panicking {
    type Response = Response;

    fn dispatch(
        &self,
        request: &Request,
        _context: DispatchContext<'_>,
    ) -> Result<Option<Self::Response>, DispatchError> {
        let id = request.id.clone().unwrap_or(Value::Null);
        match request.method.as_str() {
            // `tools/call` runs on the concurrent path, everything else on the
            // synchronous one; both must contain the panic.
            "boom" | "tools/call" => panic!("release panic probe"),
            "strategy" => Ok(Some(Response::success(
                id,
                json!({ "panic": if cfg!(panic = "abort") { "abort" } else { "unwind" } }),
            ))),
            _ => Ok(Some(Response::success(id, json!({})))),
        }
    }

    fn error_response(&self, id: Value, code: i64, message: String) -> Self::Response {
        Response::error(id, code, message)
    }
}

fn main() -> ExitCode {
    match Server::new(Panicking).serve_io(stdin().lock(), &mut stdout()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("panicmcp: {error}");
            ExitCode::FAILURE
        }
    }
}
