//! The shared Paperless client (`symdesk_ingest::paperless::Client`) and the CLI
//! path that uses it, checked against loopback fakes.
//!
//! * The origin of a server-supplied `next` link: the configured instance only.
//!   The token goes nowhere else.
//! * The overall bound of a document download.
#![cfg(unix)]
#![deny(unsafe_code)]

#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "support/mcp_client.rs"]
mod mcp_client;

#[path = "support/paperless_fake.rs"]
mod paperless_fake;

use mcp_client::Sandbox;
use paperless_fake::{FakeSpec, PaperlessFake};
use serde_json::{Value, json};
use symdesk_ingest::paperless::Client;

const TOKEN: &str = "client-bounds-token-0123456789";

fn documents(count: i64) -> Vec<Value> {
    (1..=count)
        .map(|id| {
            json!({
                "id": id,
                "title": format!("doc {id}"),
                "original_file_name": format!("doc-{id}.txt"),
                "mime_type": "text/plain",
                "file_type": ".txt",
                "created": "2024-01-02T09:00:00Z",
                "created_date": "2024-01-02",
                "added": "2024-01-02T09:05:00Z",
                "modified": "2024-01-02T09:10:00Z",
                "page_count": 1,
            })
        })
        .collect()
}

/// One document per page, so every listing follows a `next` link.
fn fake(next_base: Option<String>, documents: Vec<Value>) -> PaperlessFake {
    PaperlessFake::start(
        serde_json::from_value::<FakeSpec>(json!({
            "token": TOKEN,
            "page_size": 1,
            "documents": documents,
            "entities": {},
            "files": {},
            "next_base": next_base,
        }))
        .expect("fake spec"),
    )
}

/// The same loopback instance under another host name: a different origin.
fn other_host(url: &str) -> String {
    url.replacen("127.0.0.1", "localhost", 1)
}

/// A `next` link naming another host is not followed. The first page comes
/// from the configured instance; nothing reaches the other host.
#[test]
fn a_next_link_on_another_host_is_not_followed() {
    let elsewhere = fake(None, documents(2));
    let instance = fake(Some(other_host(&elsewhere.url)), documents(2));
    let client = Client::new(instance.url.as_str(), TOKEN);
    assert!(
        client.list_documents("", 0, &[]).is_err(),
        "a foreign next link must stop the listing"
    );
    assert_eq!(
        elsewhere.take(),
        Vec::<String>::new(),
        "the token went elsewhere"
    );
    assert_eq!(
        instance.take().len(),
        1,
        "only the first page was requested"
    );
}

/// The same host on another scheme is another origin, refused by name.
#[test]
fn a_next_link_on_another_scheme_is_refused_as_another_origin() {
    // The same host and port, `https` instead of `http`: the next link is refused
    // by name, so no TLS attempt is made and the error names the origin.
    let instance = fake(None, documents(2));
    let secure = instance.url.replacen("http://", "https://", 1);
    let next = fake(Some(secure), documents(2));
    let listing = Client::new(next.url.as_str(), TOKEN);
    let message = match listing.list_documents("", 0, &[]) {
        Err(message) => message,
        Ok(_) => panic!("a next link on another scheme was followed"),
    };
    assert!(message.contains("origin"), "{message}");
    assert_eq!(next.take().len(), 1, "only the first page was requested");
}

/// The port of a same-host link is the configured one (the Go contract pins it);
/// a link that leaves the host, or the scheme, is refused in the resolver itself.
#[test]
fn the_resolver_keeps_the_configured_origin() {
    let client = Client::new("http://127.0.0.1:8080", TOKEN);
    assert_eq!(
        client
            .resolve_next_url("http://127.0.0.1/api/documents/?page=2")
            .expect("same host"),
        "http://127.0.0.1:8080/api/documents/?page=2"
    );
    assert_eq!(
        client
            .resolve_next_url("/api/documents/?page=3")
            .expect("relative"),
        "http://127.0.0.1:8080/api/documents/?page=3"
    );
    assert!(client.resolve_next_url("https://127.0.0.1:8080/x").is_err());
    assert!(client.resolve_next_url("http://other.example/x").is_err());
    assert!(client.resolve_next_url("//other.example/x").is_err());
}

/// A host that differs only by a trailing dot, or an IPv4 address in its
/// IPv6-mapped form, is another origin: the link is refused, not normalised.
#[test]
fn a_next_link_with_an_equivalent_but_different_host_is_refused() {
    let localhost = Client::new("http://localhost:8080", TOKEN);
    assert!(localhost.resolve_next_url("http://localhost./x").is_err());
    let loopback = Client::new("http://127.0.0.1:8080", TOKEN);
    assert!(
        loopback
            .resolve_next_url("http://[::ffff:127.0.0.1]:8080/x")
            .is_err()
    );
}

/// The CLI shares the client: `paperless migrate` refuses the same link.
#[test]
fn the_cli_refuses_a_next_link_on_another_host() {
    let elsewhere = fake(None, documents(2));
    let instance = fake(Some(other_host(&elsewhere.url)), documents(2));
    let sandbox = Sandbox::new("paperless-next-origin");
    let vault = sandbox.root.join("vault");
    // `paperless migrate` takes its vault from the ingest configuration.
    let output = sandbox
        .command(&[
            "paperless",
            "migrate",
            "--base-url",
            instance.url.as_str(),
            "--token",
            TOKEN,
        ])
        .env("SYMINGEST_VAULT", &vault)
        .output()
        .expect("run symdesk");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        !output.status.success(),
        "the migration must fail: {stderr}"
    );
    assert!(stderr.contains("origin"), "{stderr}");
    assert_eq!(
        elsewhere.take(),
        Vec::<String>::new(),
        "the token went elsewhere"
    );
    assert_eq!(
        instance.take().len(),
        1,
        "only the first page was requested"
    );
}

/// A download has an overall bound. A body that trickles in for longer than
/// the bound is cut off with an error, not left to run to its end.
#[test]
fn a_trickling_download_is_cut_off_by_the_download_bound() {
    use std::{
        io::{Read, Write},
        net::TcpListener,
        thread,
        time::Instant,
    };
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
    let address = listener.local_addr().expect("address");
    thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut request = [0_u8; 4096];
            let _ = stream.read(&mut request);
            let head = b"HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nContent-Length: 100000\r\nConnection: close\r\n\r\n";
            if stream.write_all(head).is_err() {
                return;
            }
            // One byte every 200 ms for about 15 s: far longer than the bound below.
            for _ in 0..75 {
                if stream
                    .write_all(b"x")
                    .and_then(|()| stream.flush())
                    .is_err()
                {
                    return;
                }
                thread::sleep(std::time::Duration::from_millis(200));
            }
        }
    });
    let client = Client::new(format!("http://{address}"), TOKEN)
        .with_download_timeout(std::time::Duration::from_secs(2));
    let started = Instant::now();
    let mut body = Vec::new();
    let result = client.download_document(1, &mut body);
    assert!(result.is_err(), "a trickling body must be cut off");
    assert!(
        started.elapsed() < std::time::Duration::from_secs(10),
        "the download ran for {:?}",
        started.elapsed()
    );
}
