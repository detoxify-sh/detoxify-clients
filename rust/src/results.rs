//! Asynchronous calls: what `submit` answers with, what `get_result` finds, and how
//! `wait_for_result` spaces its asks.

use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{AnalyzeResult, Error};

/// How long `wait_for_result` waits for a result unless told otherwise.
pub const DEFAULT_WAIT_TIMEOUT: Duration = Duration::from_secs(60);

/// The waits between `wait_for_result`'s asks: half a second, doubling, never over five.
const FIRST_WAIT: Duration = Duration::from_millis(500);
const LONGEST_WAIT: Duration = Duration::from_secs(5);

/// What `submit` answers with: where the result will be.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Submission {
    /// The result's id: what `get_result` takes, and what a webhook's delivery names.
    pub id: String,
    /// Always `pending`: the text has been taken, not scored.
    pub status: String,
    /// The environment the call named.
    pub environment: String,
}

/// Why an asynchronous call could not be scored: one of the API's error codes, and its
/// meaning.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResultError {
    /// The API's stable error code, such as `analysis_timeout`.
    pub code: String,
    /// For people, and it may change.
    pub message: String,
}

/// The result of an asynchronous call, as `get_result` finds it: not scored yet, scored, or
/// failed.
///
/// ```no_run
/// # async fn run(detoxify: detoxify_sh::Detoxify, id: &str) -> Result<(), detoxify_sh::Error> {
/// use detoxify_sh::AsyncResult;
///
/// match detoxify.get_result(id).await? {
///     AsyncResult::Pending { .. } => println!("not scored yet"),
///     AsyncResult::Completed { result, .. } => println!("{}", result.scores.toxicity),
///     AsyncResult::Failed { error, .. } => println!("{}", error.code),
/// }
/// # Ok(())
/// # }
/// ```
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(try_from = "Fetched")]
pub enum AsyncResult {
    /// Not scored yet.
    Pending {
        /// The result's id.
        id: String,
    },
    /// Scored.
    Completed {
        /// The result's id.
        id: String,
        /// What `analyze` would have answered.
        result: AnalyzeResult,
    },
    /// It could not be scored. This is a result, not an [`Error`]: it is returned in `Ok`.
    Failed {
        /// The result's id.
        id: String,
        /// Why.
        error: ResultError,
    },
}

impl AsyncResult {
    /// The result's id, whatever its status.
    pub fn id(&self) -> &str {
        match self {
            Self::Pending { id } | Self::Completed { id, .. } | Self::Failed { id, .. } => id,
        }
    }

    /// The status as the API names it: `pending`, `completed` or `failed`.
    pub fn status(&self) -> &'static str {
        match self {
            Self::Pending { .. } => "pending",
            Self::Completed { .. } => "completed",
            Self::Failed { .. } => "failed",
        }
    }

    /// Whether it is not scored yet.
    pub fn is_pending(&self) -> bool {
        matches!(self, Self::Pending { .. })
    }
}

/// The API's answer to a request for a result, before it is checked. Without a string `id`
/// and `status` it does not parse.
#[derive(Deserialize)]
struct Fetched {
    id: String,
    status: String,
    #[serde(default)]
    result: Option<Value>,
    #[serde(default)]
    error: Option<Value>,
}

impl TryFrom<Fetched> for AsyncResult {
    type Error = &'static str;

    /// A completed result must carry scores that pass the rule every result is read by, and
    /// a failed one must say why. Anything else is not an answer, which the caller reports as
    /// `unexpected_response`.
    fn try_from(fetched: Fetched) -> Result<Self, Self::Error> {
        let Fetched {
            id,
            status,
            result,
            error,
        } = fetched;

        match status.as_str() {
            "pending" => Ok(Self::Pending { id }),
            "completed" => read_result(result)
                .map(|result| Self::Completed { id, result })
                .ok_or("a completed result without its scores"),
            "failed" => read_error(error)
                .map(|error| Self::Failed { id, error })
                .ok_or("a failed result that does not say why"),
            _ => Err("a status that is none of pending, completed and failed"),
        }
    }
}

/// Scores as `analyze` answers with them, read by the rule every result is read by; `None`
/// for anything else.
pub(crate) fn read_result(json: Option<Value>) -> Option<AnalyzeResult> {
    serde_json::from_value(json?).ok()
}

/// `{code, message}`, both strings; `None` for anything else.
pub(crate) fn read_error(json: Option<Value>) -> Option<ResultError> {
    serde_json::from_value(json?).ok()
}

/// The waits of one `wait_for_result`: how long each is, and when they have run out.
pub(crate) struct Waits {
    timeout: Duration,
    waited: Duration,
    next: Duration,
}

impl Waits {
    pub(crate) fn new(timeout: Duration) -> Self {
        Self {
            timeout,
            waited: Duration::ZERO,
            next: FIRST_WAIT,
        }
    }

    /// How long to wait before asking again, or `wait_timeout` when that wait would take the
    /// waits past the limit.
    pub(crate) fn next(&mut self) -> Result<Duration, Error> {
        let wait = self.next;

        if self.waited + wait > self.timeout {
            return Err(Error::wait_timeout(format!(
                "The result was still pending after {} seconds of waiting.",
                self.waited.as_secs_f64()
            )));
        }
        self.waited += wait;
        self.next = (wait * 2).min(LONGEST_WAIT);

        Ok(wait)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn waits(timeout: Duration) -> (Vec<f64>, Error) {
        let mut waits = Waits::new(timeout);
        let mut taken = Vec::new();

        loop {
            match waits.next() {
                Ok(wait) => taken.push(wait.as_secs_f64()),
                Err(error) => return (taken, error),
            }
        }
    }

    #[test]
    fn the_wait_doubles_from_half_a_second_to_five_and_may_add_up_to_the_limit() {
        let (taken, error) = waits(Duration::from_secs(20));

        // 0.5 + 1 + 2 + 4 + 5 + 5 is 17.5, and one more would pass 20.
        assert_eq!(taken, [0.5, 1.0, 2.0, 4.0, 5.0, 5.0]);
        assert_eq!((error.code(), error.status()), (Some("wait_timeout"), None));
        assert!(error.message().contains("17.5 seconds"), "{error}");
        // Exactly the limit is still good.
        assert_eq!(waits(Duration::from_millis(1500)).0, [0.5, 1.0]);
        assert_eq!(waits(Duration::from_millis(1499)).0, [0.5]);
        let (taken, error) = waits(Duration::ZERO);

        assert!(taken.is_empty());
        assert!(error.message().contains("after 0 seconds"), "{error}");
    }

    #[test]
    fn a_result_is_read_by_its_status() {
        let read = |json: &str| serde_json::from_str::<AsyncResult>(json).ok();

        assert_eq!(
            read(r#"{"id":"a","status":"pending","result":7,"error":null}"#),
            Some(AsyncResult::Pending { id: "a".into() })
        );
        let completed = read(
            r#"{"id":"a","status":"completed","result":{"model":"granite","scores":{"toxicity":1}}}"#,
        )
        .unwrap();

        assert_eq!((completed.id(), completed.status()), ("a", "completed"));
        assert!(matches!(
            &completed,
            AsyncResult::Completed { result, .. }
                if result.model == "granite" && result.scores.toxicity == 1.0
        ));
        assert_eq!(
            read(r#"{"id":"a","status":"failed","error":{"code":"c","message":"m","more":1}}"#),
            Some(AsyncResult::Failed {
                id: "a".into(),
                error: ResultError {
                    code: "c".into(),
                    message: "m".into()
                }
            })
        );
        for rubbish in [
            r#"{"status":"pending"}"#,
            r#"{"id":7,"status":"pending"}"#,
            r#"{"id":"a"}"#,
            r#"{"id":"a","status":"archived"}"#,
            r#"{"id":"a","status":"completed"}"#,
            r#"{"id":"a","status":"completed","result":{"model":"original","scores":{}}}"#,
            r#"{"id":"a","status":"failed"}"#,
            r#"{"id":"a","status":"failed","error":{"code":"c"}}"#,
            r#"{"id":"a","status":"failed","error":{"code":"c","message":5}}"#,
            r#"[]"#,
        ] {
            assert_eq!(read(rubbish), None, "{rubbish}");
        }
    }
}
