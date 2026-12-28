use reqwest::blocking::{RequestBuilder, Response};
use reqwest::StatusCode;
use std::time::{Duration, Instant};

pub(super) struct QueryBudget {
    deadline: Instant,
    retried: bool,
}

impl QueryBudget {
    pub(super) fn new() -> Self {
        Self {
            deadline: Instant::now() + Duration::from_secs(8),
            retried: false,
        }
    }

    pub(super) fn timeout(&self) -> Result<Duration, String> {
        let remaining = self.deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err("lyric request timed out".to_string());
        }
        Ok(remaining.min(Duration::from_secs(4)))
    }

    pub(super) fn pause(&self, delay: Duration) -> Result<(), String> {
        if self.timeout()? <= delay {
            return Err("lyric request timed out".to_string());
        }
        std::thread::sleep(delay);
        Ok(())
    }

    pub(super) fn read<T>(
        &mut self,
        request: RequestBuilder,
        read_body: impl Fn(Response) -> reqwest::Result<T>,
    ) -> Result<(StatusCode, T), String> {
        let send = |request: RequestBuilder, timeout| {
            let response = request.timeout(timeout).send()?;
            let status = response.status();
            read_body(response).map(|body| (status, body))
        };
        let retry = if self.retried {
            None
        } else {
            request.try_clone()
        };
        match (send(request, self.timeout()?), retry) {
            (Err(error), Some(request))
                if error.is_connect()
                    || error.is_timeout()
                    || error.is_request()
                    || error.is_body()
                    || error.is_decode() =>
            {
                self.retried = true;
                self.pause(Duration::from_millis(150))?;
                send(request, self.timeout()?)
            }
            (result, _) => result,
        }
        .map_err(|error| error.without_url().to_string())
    }
}
