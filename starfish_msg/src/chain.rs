//! Printing an error with its causes, once each.
//!
//! Not part of the protocol, but the agent and the controller both log the
//! errors of the same WebSocket library, and this is the crate they share.

use std::error::Error;

/// An error and its causes joined by `: `, like anyhow's `{:#}`, except that a
/// cause whose message its parent already ends with is left out.
///
/// `tokio_websockets::Error` displays an I/O or TLS error as that error's own
/// message *and* returns it as its source, so `{:#}` logged "Connection
/// refused (os error 111): Connection refused (os error 111)".
///
/// Pass an `anyhow::Error` as `err.as_ref()`.
pub fn error_chain(err: &(dyn Error + 'static)) -> String {
    let mut out = err.to_string();
    let mut last = out.clone();
    let mut source = err.source();

    while let Some(cause) = source {
        let text = cause.to_string();

        if text != last && !last.ends_with(&format!(": {text}")) {
            out.push_str(": ");
            out.push_str(&text);
        }

        last = text;
        source = cause.source();
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fmt;

    /// An error shaped like `tokio_websockets::Error::Io`: its message is its
    /// source's.
    #[derive(Debug)]
    struct Echo(std::io::Error);

    impl fmt::Display for Echo {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            self.0.fmt(f)
        }
    }

    impl Error for Echo {
        fn source(&self) -> Option<&(dyn Error + 'static)> {
            Some(&self.0)
        }
    }

    /// An error with its own message and a source.
    #[derive(Debug)]
    struct Context(&'static str, Box<dyn Error + 'static>);

    impl fmt::Display for Context {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str(self.0)
        }
    }

    impl Error for Context {
        fn source(&self) -> Option<&(dyn Error + 'static)> {
            Some(self.1.as_ref())
        }
    }

    fn refused() -> std::io::Error {
        std::io::Error::new(std::io::ErrorKind::ConnectionRefused, "Connection refused")
    }

    #[test]
    fn prints_a_repeated_cause_once() {
        let err = Context("Unable to connect", Box::new(Echo(refused())));

        assert_eq!(error_chain(&err), "Unable to connect: Connection refused");
    }

    #[test]
    fn keeps_every_distinct_cause() {
        let err = Context(
            "Disconnected",
            Box::new(Context("Unable to connect", Box::new(refused()))),
        );

        assert_eq!(
            error_chain(&err),
            "Disconnected: Unable to connect: Connection refused"
        );
    }

    #[test]
    fn leaves_out_a_cause_its_parent_already_quotes() {
        let err = Context("TLS failed: Connection refused", Box::new(refused()));

        assert_eq!(error_chain(&err), "TLS failed: Connection refused");
    }
}
