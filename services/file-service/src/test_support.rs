use std::collections::{HashMap, HashSet};
use std::net::TcpListener;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Once};

use actix_web::{web, App, HttpRequest, HttpResponse, HttpServer};
use bytes::Bytes;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener as TokioTcpListener;

use crate::config::{AppConfig, AwsConfig, ServerConfig, SnsConfig};
use crate::events::EventPublisher;
use crate::metadata::MetadataClient;
use crate::storage::S3Client;

static INIT_AWS_ENV: Once = Once::new();

pub fn init_aws_env() {
    INIT_AWS_ENV.call_once(|| {
        std::env::set_var("AWS_ACCESS_KEY_ID", "test-access-key");
        std::env::set_var("AWS_SECRET_ACCESS_KEY", "test-secret-key");
        std::env::set_var("AWS_EC2_METADATA_DISABLED", "true");
    });
}

#[derive(Debug, Clone)]
pub struct PublishedSns {
    pub topic_arn: String,
    pub message: String,
    pub message_group_id: Option<String>,
    pub message_deduplication_id: Option<String>,
}

type S3ObjectMap = HashMap<(String, String), (Vec<u8>, String)>;

#[derive(Default)]
pub struct MockAwsState {
    pub s3_objects: Mutex<S3ObjectMap>,
    pub s3_fail: AtomicBool,
    pub dynamo_tables: Mutex<HashMap<String, Vec<Value>>>,
    pub dynamo_fail: AtomicBool,
    pub sns_events: Mutex<Vec<PublishedSns>>,
    pub sns_fail: AtomicBool,
    pub redis_keys: Mutex<HashSet<String>>,
}

impl MockAwsState {
    pub fn set_redis_key(&self, key: &str) {
        self.redis_keys.lock().unwrap().insert(key.to_string());
    }

    pub fn clear_redis_key(&self, key: &str) {
        self.redis_keys.lock().unwrap().remove(key);
    }

    pub fn published_events(&self) -> Vec<PublishedSns> {
        self.sns_events.lock().unwrap().clone()
    }
}

pub struct TestEnv {
    pub state: Arc<MockAwsState>,
    pub config: AppConfig,
    pub s3: S3Client,
    pub meta: MetadataClient,
    pub events: EventPublisher,
    pub redis_cm: redis::aio::ConnectionManager,
    pub aws_endpoint: String,
}

impl TestEnv {
    pub async fn new() -> Self {
        Self::with_options(
            104_857_600,
            Some("arn:aws:sns:us-east-1:000000000000:file-events".into()),
        )
        .await
    }

    pub async fn with_options(max_upload_bytes: u64, topic_arn: Option<String>) -> Self {
        init_aws_env();
        let state = Arc::new(MockAwsState::default());

        // Start local HTTP stub for S3, DynamoDB, and SNS.
        let std_listener = TcpListener::bind("127.0.0.1:0").expect("bind mock aws");
        let aws_port = std_listener.local_addr().unwrap().port();
        let aws_endpoint = format!("http://127.0.0.1:{aws_port}");

        let state_for_http = state.clone();
        let server = HttpServer::new(move || {
            App::new()
                .app_data(web::Data::new(state_for_http.clone()))
                .app_data(web::PayloadConfig::new(10 * 1024 * 1024))
                .default_service(web::to(handle_aws_request))
        })
        .workers(1)
        .disable_signals()
        .listen(std_listener)
        .expect("listen mock aws")
        .run();

        tokio::spawn(server);

        // Start minimal local RESP stub for Redis.
        let redis_listener = TokioTcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind mock redis");
        let redis_port = redis_listener.local_addr().unwrap().port();
        let state_for_redis = state.clone();
        tokio::spawn(run_mock_redis(redis_listener, state_for_redis));

        let config = AppConfig {
            server: ServerConfig {
                port: 8082,
                max_upload_bytes,
            },
            aws: AwsConfig {
                region: "us-east-1".into(),
                endpoint_url: Some(aws_endpoint.clone()),
                s3_bucket: "otterworks-files".into(),
                dynamodb_table: "otterworks-file-metadata".into(),
                dynamodb_folders_table: "otterworks-folders".into(),
                dynamodb_versions_table: "otterworks-file-versions".into(),
                dynamodb_shares_table: "otterworks-file-shares".into(),
            },
            sns: SnsConfig { topic_arn },
        };

        let s3 = S3Client::new(&config.aws).await;
        let meta = MetadataClient::new(&config.aws).await;
        let events = EventPublisher::new(&config.sns, &config.aws).await;

        let redis_client =
            redis::Client::open(format!("redis://127.0.0.1:{redis_port}")).expect("redis url");
        let redis_cm = redis::aio::ConnectionManager::new(redis_client)
            .await
            .expect("connect mock redis");

        Self {
            state,
            config,
            s3,
            meta,
            events,
            redis_cm,
            aws_endpoint,
        }
    }
}

async fn handle_aws_request(
    req: HttpRequest,
    body: Bytes,
    state: web::Data<Arc<MockAwsState>>,
) -> HttpResponse {
    // DynamoDB requests always carry `x-amz-target: DynamoDB_20120810.<Op>`
    if let Some(target) = req
        .headers()
        .get("x-amz-target")
        .and_then(|v| v.to_str().ok())
    {
        if target.starts_with("DynamoDB_") {
            return handle_dynamodb(target, &body, &state);
        }
    }

    // SNS requests are POST / with form-urlencoded Action=Publish
    if req.method() == actix_web::http::Method::POST && req.path() == "/" {
        let body_str = String::from_utf8_lossy(&body);
        if body_str.contains("Action=Publish") {
            return handle_sns(&body_str, &state);
        }
    }

    // Otherwise handle as path-style S3: /{bucket}/{key...}
    handle_s3(&req, &body, &state)
}

fn handle_s3(req: &HttpRequest, body: &Bytes, state: &MockAwsState) -> HttpResponse {
    if state.s3_fail.load(Ordering::SeqCst) {
        return HttpResponse::InternalServerError()
            .content_type("application/xml")
            .body("<Error><Code>InternalError</Code><Message>forced s3 error</Message></Error>");
    }

    let trimmed = req.path().trim_start_matches('/');
    let mut parts = trimmed.splitn(2, '/');
    let bucket = parts.next().unwrap_or_default().to_string();
    let key = parts.next().unwrap_or_default().to_string();

    if bucket == "otterworks-files-chaos-nonexistent" || bucket.starts_with("nonexistent-") {
        return HttpResponse::NotFound()
            .content_type("application/xml")
            .body("<Error><Code>NoSuchBucket</Code><Message>The specified bucket does not exist</Message></Error>");
    }

    match *req.method() {
        actix_web::http::Method::PUT => {
            if let Some(copy_source) = req
                .headers()
                .get("x-amz-copy-source")
                .and_then(|v| v.to_str().ok())
            {
                let src_trimmed = copy_source.trim_start_matches('/');
                let mut src_parts = src_trimmed.splitn(2, '/');
                let src_bucket = src_parts.next().unwrap_or_default().to_string();
                let src_key = src_parts.next().unwrap_or_default().to_string();

                let mut map = state.s3_objects.lock().unwrap();
                if let Some(obj) = map.get(&(src_bucket, src_key)).cloned() {
                    map.insert((bucket, key), obj);
                    HttpResponse::Ok().content_type("application/xml").body(
                        "<CopyObjectResult><ETag>\"copied-etag\"</ETag><LastModified>2026-01-01T00:00:00.000Z</LastModified></CopyObjectResult>",
                    )
                } else {
                    HttpResponse::NotFound().content_type("application/xml").body(
                        "<Error><Code>NoSuchKey</Code><Message>source key missing</Message></Error>",
                    )
                }
            } else {
                let ct = req
                    .headers()
                    .get("content-type")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("application/octet-stream")
                    .to_string();
                state
                    .s3_objects
                    .lock()
                    .unwrap()
                    .insert((bucket, key), (body.to_vec(), ct));
                HttpResponse::Ok()
                    .insert_header(("ETag", "\"test-etag\""))
                    .finish()
            }
        }
        actix_web::http::Method::GET => {
            let map = state.s3_objects.lock().unwrap();
            if let Some((data, ct)) = map.get(&(bucket, key)) {
                HttpResponse::Ok()
                    .content_type(ct.as_str())
                    .body(data.clone())
            } else {
                HttpResponse::NotFound()
                    .content_type("application/xml")
                    .body("<Error><Code>NoSuchKey</Code><Message>not found</Message></Error>")
            }
        }
        actix_web::http::Method::DELETE => {
            state.s3_objects.lock().unwrap().remove(&(bucket, key));
            HttpResponse::NoContent().finish()
        }
        _ => HttpResponse::MethodNotAllowed().finish(),
    }
}

fn handle_sns(body: &str, state: &MockAwsState) -> HttpResponse {
    if state.sns_fail.load(Ordering::SeqCst) {
        return HttpResponse::InternalServerError()
            .content_type("text/xml")
            .body("<ErrorResponse><Error><Code>InternalFailure</Code><Message>forced sns error</Message></Error></ErrorResponse>");
    }

    let params: HashMap<String, String> = url_decode_form(body);
    let event = PublishedSns {
        topic_arn: params.get("TopicArn").cloned().unwrap_or_default(),
        message: params.get("Message").cloned().unwrap_or_default(),
        message_group_id: params.get("MessageGroupId").cloned(),
        message_deduplication_id: params.get("MessageDeduplicationId").cloned(),
    };
    state.sns_events.lock().unwrap().push(event);

    HttpResponse::Ok().content_type("text/xml").body(
        "<PublishResponse xmlns=\"http://sns.amazonaws.com/doc/2010-03-31/\"><PublishResult><MessageId>msg-test-1</MessageId></PublishResult><ResponseMetadata><RequestId>req-test-1</RequestId></ResponseMetadata></PublishResponse>",
    )
}

fn url_decode_form(body: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for pair in body.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            map.insert(percent_decode(k), percent_decode(v));
        }
    }
    map
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                if let Ok(hex) =
                    u8::from_str_radix(&String::from_utf8_lossy(&bytes[i + 1..i + 3]), 16)
                {
                    out.push(hex);
                    i += 3;
                } else {
                    out.push(b'%');
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn handle_dynamodb(target: &str, body: &Bytes, state: &MockAwsState) -> HttpResponse {
    if state.dynamo_fail.load(Ordering::SeqCst) {
        return HttpResponse::InternalServerError()
            .content_type("application/x-amz-json-1.0")
            .json(json!({
                "__type": "com.amazonaws.dynamodb.v20120810#InternalServerError",
                "message": "forced dynamo error"
            }));
    }

    let op = target.rsplit('.').next().unwrap_or("");
    let payload: Value = serde_json::from_slice(body).unwrap_or_else(|_| json!({}));
    let table = payload
        .get("TableName")
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_string();

    let mut tables = state.dynamo_tables.lock().unwrap();
    let rows = tables.entry(table).or_default();

    match op {
        "PutItem" => {
            if let Some(item) = payload.get("Item").cloned() {
                if let Some(id) = item.get("id") {
                    rows.retain(|r| r.get("id") != Some(id));
                } else if let (Some(fid), Some(ver)) = (item.get("file_id"), item.get("version")) {
                    rows.retain(|r| {
                        !(r.get("file_id") == Some(fid) && r.get("version") == Some(ver))
                    });
                }
                rows.push(item);
            }
            HttpResponse::Ok()
                .content_type("application/x-amz-json-1.0")
                .json(json!({}))
        }
        "GetItem" => {
            let key = payload.get("Key").and_then(|v| v.as_object());
            let found = key.and_then(|k| {
                rows.iter()
                    .find(|row| k.iter().all(|(col, val)| row.get(col) == Some(val)))
                    .cloned()
            });
            let resp = match found {
                Some(item) => json!({ "Item": item }),
                None => json!({}),
            };
            HttpResponse::Ok()
                .content_type("application/x-amz-json-1.0")
                .json(resp)
        }
        "DeleteItem" => {
            if let Some(k) = payload.get("Key").and_then(|v| v.as_object()) {
                rows.retain(|row| !k.iter().all(|(col, val)| row.get(col) == Some(val)));
            }
            HttpResponse::Ok()
                .content_type("application/x-amz-json-1.0")
                .json(json!({}))
        }
        "UpdateItem" => {
            let key = payload.get("Key").and_then(|v| v.as_object());
            let idx = key.and_then(|k| {
                rows.iter()
                    .position(|row| k.iter().all(|(col, val)| row.get(col) == Some(val)))
            });

            let condition = payload
                .get("ConditionExpression")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if condition.contains("attribute_exists(id)") && idx.is_none() {
                return HttpResponse::BadRequest()
                    .content_type("application/x-amz-json-1.0")
                    .json(json!({
                        "__type": "com.amazonaws.dynamodb.v20120810#ConditionalCheckFailedException",
                        "message": "The conditional request failed"
                    }));
            }

            if let Some(i) = idx {
                let expr = payload
                    .get("UpdateExpression")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let names = payload
                    .get("ExpressionAttributeNames")
                    .and_then(|v| v.as_object());
                let vals = payload
                    .get("ExpressionAttributeValues")
                    .and_then(|v| v.as_object());
                if let Some(obj) = rows[i].as_object_mut() {
                    apply_update_expression(obj, expr, names, vals);
                }
            }

            HttpResponse::Ok()
                .content_type("application/x-amz-json-1.0")
                .json(json!({}))
        }
        "Scan" => {
            let filter = payload
                .get("FilterExpression")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let vals = payload
                .get("ExpressionAttributeValues")
                .and_then(|v| v.as_object());
            let matched: Vec<Value> = rows
                .iter()
                .filter(|row| matches_filter(row, filter, vals))
                .cloned()
                .collect();
            let count = matched.len();
            HttpResponse::Ok()
                .content_type("application/x-amz-json-1.0")
                .json(json!({
                    "Items": matched,
                    "Count": count,
                    "ScannedCount": rows.len()
                }))
        }
        "Query" => {
            let key_cond = payload
                .get("KeyConditionExpression")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let vals = payload
                .get("ExpressionAttributeValues")
                .and_then(|v| v.as_object());
            let scan_forward = payload
                .get("ScanIndexForward")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);

            let mut matched: Vec<Value> = rows
                .iter()
                .filter(|row| matches_filter(row, key_cond, vals))
                .cloned()
                .collect();

            matched.sort_by_key(|row| {
                row.get("version")
                    .and_then(|v| v.get("N"))
                    .and_then(|n| n.as_str())
                    .and_then(|s| s.parse::<u32>().ok())
                    .unwrap_or(0)
            });
            if !scan_forward {
                matched.reverse();
            }

            let count = matched.len();
            HttpResponse::Ok()
                .content_type("application/x-amz-json-1.0")
                .json(json!({
                    "Items": matched,
                    "Count": count,
                    "ScannedCount": count
                }))
        }
        _ => HttpResponse::BadRequest()
            .content_type("application/x-amz-json-1.0")
            .json(json!({ "message": format!("unsupported op: {op}") })),
    }
}

fn apply_update_expression(
    obj: &mut serde_json::Map<String, Value>,
    expr: &str,
    names: Option<&serde_json::Map<String, Value>>,
    vals: Option<&serde_json::Map<String, Value>>,
) {
    let (set_part, remove_part) = if let Some(idx) = expr.find("REMOVE ") {
        (&expr[..idx], Some(&expr[idx + "REMOVE ".len()..]))
    } else {
        (expr, None)
    };

    if let Some(rest) = set_part.trim().strip_prefix("SET ") {
        for assignment in rest.split(',') {
            if let Some((lhs, rhs)) = assignment.split_once('=') {
                let lhs = lhs.trim();
                let rhs = rhs.trim();
                let attr_name = names
                    .and_then(|n| n.get(lhs))
                    .and_then(|v| v.as_str())
                    .unwrap_or(lhs);
                if let Some(val) = vals.and_then(|v| v.get(rhs)) {
                    obj.insert(attr_name.to_string(), val.clone());
                }
            }
        }
    }

    if let Some(rem) = remove_part {
        for attr in rem.split(',') {
            let attr = attr.trim();
            if !attr.is_empty() {
                obj.remove(attr);
            }
        }
    }
}

fn matches_filter(
    row: &Value,
    filter: &str,
    vals: Option<&serde_json::Map<String, Value>>,
) -> bool {
    if filter.trim().is_empty() {
        return true;
    }

    for clause in filter.split(" AND ") {
        let clause = clause.trim();
        if let Some(inner) = clause
            .strip_prefix("attribute_not_exists(")
            .and_then(|s| s.strip_suffix(')'))
        {
            if row.get(inner.trim()).is_some() {
                return false;
            }
        } else if let Some((lhs, rhs)) = clause.split_once('=') {
            let attr = lhs.trim();
            let val_key = rhs.trim();
            let expected = vals.and_then(|v| v.get(val_key));
            if row.get(attr) != expected {
                return false;
            }
        }
    }
    true
}

async fn run_mock_redis(listener: TokioTcpListener, state: Arc<MockAwsState>) {
    while let Ok((socket, _)) = listener.accept().await {
        let st = state.clone();
        tokio::spawn(async move {
            let (reader, mut writer) = socket.into_split();
            let mut reader = BufReader::new(reader);
            loop {
                let Some(args) = read_resp_command(&mut reader).await else {
                    break;
                };
                if args.is_empty() {
                    continue;
                }
                let cmd = args[0].to_ascii_uppercase();
                let resp: Vec<u8> = match cmd.as_str() {
                    "PING" => b"+PONG\r\n".to_vec(),
                    "EXISTS" => {
                        let exists = args
                            .get(1)
                            .map(|k| st.redis_keys.lock().unwrap().contains(k))
                            .unwrap_or(false);
                        if exists {
                            b":1\r\n".to_vec()
                        } else {
                            b":0\r\n".to_vec()
                        }
                    }
                    "HELLO" => b"-ERR unknown command 'HELLO'\r\n".to_vec(),
                    _ => b"+OK\r\n".to_vec(),
                };
                if writer.write_all(&resp).await.is_err() {
                    break;
                }
            }
        });
    }
}

async fn read_resp_command<R: tokio::io::AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
) -> Option<Vec<String>> {
    let mut line = String::new();
    let n = reader.read_line(&mut line).await.ok()?;
    if n == 0 {
        return None;
    }
    let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
    if let Some(count_str) = trimmed.strip_prefix('*') {
        let count: usize = count_str.parse().ok()?;
        let mut args = Vec::with_capacity(count);
        for _ in 0..count {
            let mut len_line = String::new();
            reader.read_line(&mut len_line).await.ok()?;
            let len: usize = len_line
                .trim_end_matches(&['\r', '\n'][..])
                .strip_prefix('$')?
                .parse()
                .ok()?;
            let mut buf = vec![0u8; len + 2];
            reader.read_exact(&mut buf).await.ok()?;
            args.push(String::from_utf8_lossy(&buf[..len]).to_string());
        }
        Some(args)
    } else {
        Some(trimmed.split_whitespace().map(|s| s.to_string()).collect())
    }
}

pub enum MultipartPart<'a> {
    Text {
        name: &'a str,
        value: &'a str,
    },
    File {
        name: &'a str,
        filename: &'a str,
        content_type: &'a str,
        data: &'a [u8],
    },
}

pub fn build_multipart_body(boundary: &str, parts: &[MultipartPart<'_>]) -> Vec<u8> {
    let mut body = Vec::new();
    for part in parts {
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        match part {
            MultipartPart::Text { name, value } => {
                body.extend_from_slice(
                    format!("Content-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n")
                        .as_bytes(),
                );
            }
            MultipartPart::File {
                name,
                filename,
                content_type,
                data,
            } => {
                body.extend_from_slice(
                    format!(
                        "Content-Disposition: form-data; name=\"{name}\"; filename=\"{filename}\"\r\nContent-Type: {content_type}\r\n\r\n"
                    )
                    .as_bytes(),
                );
                body.extend_from_slice(data);
                body.extend_from_slice(b"\r\n");
            }
        }
    }
    body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
    body
}
