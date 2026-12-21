use crate::{Res, Rule};
use std::fs;
use std::path::Path;
use std::sync::Mutex;

pub struct Preset {
    pub name: &'static str,
    pub host: Option<&'static str>,
    pub header: &'static str,
    pub sigv4: bool,
    pub var: &'static str,
    pub rules: &'static [(&'static [&'static str], &'static [&'static str])],
    pub docs: &'static str,
}

const READ: &[&str] = &["GET", "HEAD"];

pub const PRESETS: &[Preset] = &[
    Preset {
        name: "openai",
        host: Some("api.openai.com"),
        header: "Authorization",
        sigv4: false,
        var: "OPENAI_API_KEY",
        rules: &[(
            &["GET", "POST"],
            &[
                "/v1/responses/*",
                "/v1/conversations/*",
                "/v1/chat/completions/*",
                "/v1/completions",
                "/v1/embeddings",
                "/v1/moderations",
                "/v1/images/*",
                "/v1/audio/*",
                "/v1/models/*",
            ],
        )],
        docs: "https://platform.openai.com/docs/api-reference/authentication",
    },
    Preset {
        name: "chatgpt",
        host: Some("chatgpt.com"),
        header: "Authorization",
        sigv4: false,
        var: "CHATGPT_ACCESS_TOKEN",
        rules: &[(&["GET", "POST"], &["/backend-api/codex/*"])],
        docs: "https://developers.openai.com/codex/auth",
    },
    Preset {
        name: "anthropic",
        host: Some("api.anthropic.com"),
        header: "x-api-key",
        sigv4: false,
        var: "ANTHROPIC_API_KEY",
        rules: &[
            (
                &["GET", "POST"],
                &["/v1/messages/*", "/v1/models/*", "/v1/complete"],
            ),
            (
                &["GET"],
                &[
                    "/api/claude_code/settings",
                    "/api/claude_code/policy_limits",
                ],
            ),
        ],
        docs: "https://docs.anthropic.com/en/api/overview",
    },
    Preset {
        name: "github",
        host: Some("api.github.com"),
        header: "Authorization",
        sigv4: false,
        var: "GITHUB_TOKEN",
        rules: &[
            (READ, &["/*"]),
            (
                &["POST", "PATCH"],
                &[
                    "/repos/*/*/issues",
                    "/repos/*/*/issues/[0-9]*",
                    "/repos/*/*/issues/[0-9]*/comments",
                    "/repos/*/*/issues/[0-9]*/labels",
                    "/repos/*/*/issues/comments/[0-9]*",
                    "/repos/*/*/pulls",
                    "/repos/*/*/pulls/[0-9]*",
                    "/repos/*/*/pulls/[0-9]*/comments",
                    "/repos/*/*/pulls/[0-9]*/reviews",
                    "/repos/*/*/pulls/comments/[0-9]*",
                ],
            ),
        ],
        docs: "https://docs.github.com/en/rest/authentication/authenticating-to-the-rest-api",
    },
    Preset {
        name: "stripe",
        host: Some("api.stripe.com"),
        header: "Authorization",
        sigv4: false,
        var: "STRIPE_SECRET_KEY",
        rules: &[
            (READ, &["/v1/*"]),
            (
                &["POST"],
                &[
                    "/v1/customers/*",
                    "/v1/products/*",
                    "/v1/prices/*",
                    "/v1/checkout/sessions/*",
                    "/v1/payment_links/*",
                    "/v1/payment_intents/*",
                    "/v1/setup_intents/*",
                    "/v1/invoices/*",
                    "/v1/subscriptions/*",
                ],
            ),
        ],
        docs: "https://docs.stripe.com/api/authentication",
    },
    Preset {
        name: "gemini",
        host: Some("generativelanguage.googleapis.com"),
        header: "x-goog-api-key",
        sigv4: false,
        var: "GEMINI_API_KEY",
        rules: &[(&["GET", "POST"], &["/v1beta/models/*", "/v1/models/*"])],
        docs: "https://ai.google.dev/api",
    },
    Preset {
        name: "openrouter",
        host: Some("openrouter.ai"),
        header: "Authorization",
        sigv4: false,
        var: "OPENROUTER_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/api/v1/chat/completions",
                    "/api/v1/completions",
                    "/api/v1/embeddings",
                ],
            ),
            (
                READ,
                &[
                    "/api/v1/models/*",
                    "/api/v1/generation",
                    "/api/v1/key",
                    "/api/v1/credits",
                    "/api/v1/providers",
                ],
            ),
        ],
        docs: "https://openrouter.ai/docs/api-reference/authentication",
    },
    Preset {
        name: "mistral",
        host: Some("api.mistral.ai"),
        header: "Authorization",
        sigv4: false,
        var: "MISTRAL_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/v1/chat/completions",
                    "/v1/fim/completions",
                    "/v1/agents/completions",
                    "/v1/embeddings",
                    "/v1/moderations",
                    "/v1/chat/moderations",
                    "/v1/ocr",
                ],
            ),
            (READ, &["/v1/models/*"]),
        ],
        docs: "https://docs.mistral.ai/api/",
    },
    Preset {
        name: "groq",
        host: Some("api.groq.com"),
        header: "Authorization",
        sigv4: false,
        var: "GROQ_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/openai/v1/chat/completions",
                    "/openai/v1/responses",
                    "/openai/v1/embeddings",
                    "/openai/v1/audio/*",
                ],
            ),
            (READ, &["/openai/v1/models/*"]),
        ],
        docs: "https://console.groq.com/docs/api-reference",
    },
    Preset {
        name: "xai",
        host: Some("api.x.ai"),
        header: "Authorization",
        sigv4: false,
        var: "XAI_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/v1/chat/completions",
                    "/v1/completions",
                    "/v1/messages",
                    "/v1/embeddings",
                    "/v1/images/generations",
                    "/v1/tokenize-text",
                ],
            ),
            (&["GET", "POST"], &["/v1/responses/*"]),
            (
                READ,
                &[
                    "/v1/models/*",
                    "/v1/language-models/*",
                    "/v1/image-generation-models/*",
                    "/v1/api-key",
                ],
            ),
        ],
        docs: "https://docs.x.ai/docs/api-reference",
    },
    Preset {
        name: "linear",
        host: Some("api.linear.app"),
        header: "Authorization",
        sigv4: false,
        var: "LINEAR_API_KEY",
        rules: &[(&["POST"], &["/graphql"])],
        docs: "https://linear.app/developers/graphql",
    },
    Preset {
        name: "slack",
        host: Some("slack.com"),
        header: "Authorization",
        sigv4: false,
        var: "SLACK_BOT_TOKEN",
        rules: &[(
            &["GET", "POST"],
            &[
                "/api/auth.test",
                "/api/chat.postMessage",
                "/api/chat.postEphemeral",
                "/api/chat.update",
                "/api/chat.getPermalink",
                "/api/chat.scheduleMessage",
                "/api/conversations.history",
                "/api/conversations.replies",
                "/api/conversations.list",
                "/api/conversations.info",
                "/api/conversations.members",
                "/api/users.list",
                "/api/users.info",
                "/api/users.conversations",
                "/api/reactions.add",
                "/api/reactions.get",
                "/api/files.getUploadURLExternal",
                "/api/files.completeUploadExternal",
                "/api/search.messages",
                "/api/team.info",
                "/api/bots.info",
                "/api/emoji.list",
            ],
        )],
        docs: "https://api.slack.com/web",
    },
    Preset {
        name: "notion",
        host: Some("api.notion.com"),
        header: "Authorization",
        sigv4: false,
        var: "NOTION_TOKEN",
        rules: &[
            (READ, &["/v1/*"]),
            (
                &["POST"],
                &[
                    "/v1/pages",
                    "/v1/search",
                    "/v1/comments",
                    "/v1/databases/*/query",
                    "/v1/data_sources/*/query",
                ],
            ),
            (&["PATCH"], &["/v1/pages/*", "/v1/blocks/*"]),
        ],
        docs: "https://developers.notion.com/reference/authentication",
    },
    Preset {
        name: "sentry",
        host: Some("sentry.io"),
        header: "Authorization",
        sigv4: false,
        var: "SENTRY_AUTH_TOKEN",
        rules: &[
            (
                READ,
                &[
                    "/api/0/organizations/*",
                    "/api/0/issues/*",
                    "/api/0/projects/",
                    "/api/0/projects/?*/?*/",
                    "/api/0/projects/?*/?*/events/*",
                    "/api/0/projects/?*/?*/issues/*",
                    "/api/0/projects/?*/?*/releases/*",
                    "/api/0/projects/?*/?*/environments/*",
                    "/api/0/projects/?*/?*/stats/*",
                    "/api/0/projects/?*/?*/tags/*",
                    "/api/0/projects/?*/?*/files/*",
                    "/api/0/projects/?*/?*/user-feedback/*",
                    "/api/0/projects/?*/?*/ownership/*",
                    "/api/0/projects/?*/?*/rules/*",
                    "/api/0/projects/?*/?*/replays/*",
                ],
            ),
            (
                &["POST"],
                &[
                    "/api/0/organizations/*/releases/",
                    "/api/0/organizations/*/releases/*/deploys/",
                    "/api/0/organizations/*/chunk-upload/",
                    "/api/0/organizations/*/artifactbundle/assemble/",
                    "/api/0/organizations/*/issues/*/comments/",
                ],
            ),
            (
                &["PUT"],
                &[
                    "/api/0/organizations/*/issues/",
                    "/api/0/organizations/*/issues/*/",
                    "/api/0/issues/*/",
                    "/api/0/organizations/*/releases/*/",
                ],
            ),
        ],
        docs: "https://docs.sentry.io/api/auth/",
    },
    Preset {
        name: "vercel",
        host: Some("api.vercel.com"),
        header: "Authorization",
        sigv4: false,
        var: "VERCEL_TOKEN",
        rules: &[
            (
                READ,
                &[
                    "/v6/deployments",
                    "/v13/deployments/*",
                    "/v2/deployments/*",
                    "/v3/deployments/*/events",
                    "/v9/projects",
                    "/v2/user",
                    "/v2/teams",
                ],
            ),
            (&["PATCH"], &["/v12/deployments/*/cancel"]),
        ],
        docs: "https://vercel.com/docs/rest-api",
    },
    Preset {
        name: "cloudflare",
        host: Some("api.cloudflare.com"),
        header: "Authorization",
        sigv4: false,
        var: "CLOUDFLARE_API_TOKEN",
        rules: &[
            (READ, &["/client/v4/*"]),
            (&["POST"], &["/client/v4/zones/*/purge_cache"]),
            (
                &["PUT"],
                &["/client/v4/accounts/*/storage/kv/namespaces/*/values/?*"],
            ),
        ],
        docs: "https://developers.cloudflare.com/fundamentals/api/get-started/create-token/",
    },
    Preset {
        name: "supabase",
        host: None,
        header: "apikey",
        sigv4: false,
        var: "SUPABASE_SECRET_KEY",
        rules: &[
            (
                &["GET", "HEAD", "POST", "PATCH"],
                &[
                    "/rest/v1/[^r]*",
                    "/rest/v1/r[^p]*",
                    "/rest/v1/rp[^c]*",
                    "/rest/v1/rpc?*",
                    "/rest/v1/r",
                    "/rest/v1/rp",
                ],
            ),
            (
                &["GET", "HEAD", "POST"],
                &["/storage/v1/object/*", "/functions/v1/*"],
            ),
        ],
        docs: "https://supabase.com/docs/guides/api/api-keys",
    },
    Preset {
        name: "resend",
        host: Some("api.resend.com"),
        header: "Authorization",
        sigv4: false,
        var: "RESEND_API_KEY",
        rules: &[
            (&["POST"], &["/emails", "/emails/batch", "/emails/*/cancel"]),
            (&["PATCH"], &["/emails/?*"]),
            (
                READ,
                &[
                    "/emails/*",
                    "/domains/*",
                    "/audiences/*",
                    "/contacts/*",
                    "/broadcasts/*",
                ],
            ),
        ],
        docs: "https://resend.com/docs/api-reference/introduction",
    },
    Preset {
        name: "twilio",
        host: Some("api.twilio.com"),
        header: "Authorization",
        sigv4: false,
        var: "TWILIO_AUTH_TOKEN",
        rules: &[
            (
                READ,
                &[
                    "/2010-04-01/Accounts/*/Messages.json",
                    "/2010-04-01/Accounts/*/Messages/*",
                    "/2010-04-01/Accounts/*/Calls.json",
                    "/2010-04-01/Accounts/*/Calls/*",
                    "/2010-04-01/Accounts/*/IncomingPhoneNumbers.json",
                    "/2010-04-01/Accounts/*/Usage/*",
                ],
            ),
            (
                &["POST"],
                &[
                    "/2010-04-01/Accounts/*/Messages.json",
                    "/2010-04-01/Accounts/*/Calls.json",
                ],
            ),
        ],
        docs: "https://www.twilio.com/docs/usage/requests-to-twilio",
    },
    Preset {
        name: "datadog",
        host: Some("api.datadoghq.com"),
        header: "DD-API-KEY",
        sigv4: false,
        var: "DD_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/api/v1/series",
                    "/api/v2/series",
                    "/api/v1/distribution_points",
                    "/api/v1/events",
                    "/api/v1/check_run",
                ],
            ),
            (READ, &["/api/v1/validate"]),
        ],
        docs: "https://docs.datadoghq.com/api/latest/authentication/",
    },
    Preset {
        name: "pagerduty",
        host: Some("api.pagerduty.com"),
        header: "Authorization",
        sigv4: false,
        var: "PAGERDUTY_API_TOKEN",
        rules: &[
            (
                READ,
                &[
                    "/incidents/*",
                    "/log_entries/*",
                    "/oncalls",
                    "/schedules/*",
                    "/escalation_policies/*",
                    "/users/*",
                    "/teams/*",
                    "/priorities",
                    "/abilities/*",
                ],
            ),
            (
                &["POST"],
                &["/incidents", "/incidents/*/notes", "/incidents/*/snooze"],
            ),
            (&["PUT"], &["/incidents", "/incidents/?*"]),
        ],
        docs: "https://developer.pagerduty.com/docs/authentication",
    },
    Preset {
        name: "jira",
        host: None,
        header: "Authorization",
        sigv4: false,
        var: "JIRA_API_TOKEN",
        rules: &[
            (
                READ,
                &["/rest/api/3/*", "/rest/api/2/*", "/rest/agile/1.0/*"],
            ),
            (
                &["POST"],
                &[
                    "/rest/api/3/issue",
                    "/rest/api/2/issue",
                    "/rest/api/3/issue/*/comment",
                    "/rest/api/2/issue/*/comment",
                    "/rest/api/3/issue/*/transitions",
                    "/rest/api/2/issue/*/transitions",
                    "/rest/api/3/issue/*/worklog",
                    "/rest/api/3/issueLink",
                    "/rest/api/3/search",
                    "/rest/api/3/search/jql",
                    "/rest/api/2/search",
                ],
            ),
            (
                &["PUT"],
                &[
                    "/rest/api/3/issue/?*",
                    "/rest/api/2/issue/?*",
                    "/rest/api/3/issue/*/assignee",
                    "/rest/api/2/issue/*/assignee",
                ],
            ),
        ],
        docs: "https://developer.atlassian.com/cloud/jira/platform/basic-auth-for-rest-apis/",
    },
    Preset {
        name: "gitlab",
        host: Some("gitlab.com"),
        header: "PRIVATE-TOKEN",
        sigv4: false,
        var: "GITLAB_TOKEN",
        rules: &[
            (
                READ,
                &[
                    "/api/v4/version",
                    "/api/v4/user",
                    "/api/v4/projects",
                    "/api/v4/projects/?*",
                    "/api/v4/projects/*/issues/*",
                    "/api/v4/projects/*/merge_requests/*",
                    "/api/v4/projects/*/repository/*",
                    "/api/v4/projects/*/pipelines/*",
                    "/api/v4/projects/*/jobs/*",
                    "/api/v4/projects/*/releases/*",
                    "/api/v4/projects/*/labels/*",
                    "/api/v4/projects/*/milestones/*",
                    "/api/v4/groups",
                    "/api/v4/groups/?*",
                    "/api/v4/groups/*/projects",
                    "/api/v4/issues/*",
                    "/api/v4/merge_requests/*",
                ],
            ),
            (
                &["POST"],
                &[
                    "/api/v4/projects/*/issues",
                    "/api/v4/projects/*/issues/*/notes",
                    "/api/v4/projects/*/issues/*/discussions",
                    "/api/v4/projects/*/merge_requests",
                    "/api/v4/projects/*/merge_requests/*/notes",
                    "/api/v4/projects/*/merge_requests/*/discussions",
                ],
            ),
            (
                &["PUT"],
                &[
                    "/api/v4/projects/*/issues/?*",
                    "/api/v4/projects/*/merge_requests/?*",
                ],
            ),
        ],
        docs: "https://docs.gitlab.com/api/rest/authentication/",
    },
    Preset {
        name: "npm",
        host: Some("registry.npmjs.org"),
        header: "Authorization",
        sigv4: false,
        var: "NPM_TOKEN",
        rules: &[(READ, &["/*"])],
        docs: "https://docs.npmjs.com/about-access-tokens",
    },
    Preset {
        name: "dockerhub",
        host: Some("auth.docker.io"),
        header: "Authorization",
        sigv4: false,
        var: "DOCKERHUB_TOKEN",
        rules: &[(&["GET"], &["/token"])],
        docs: "https://docs.docker.com/reference/api/registry/auth/",
    },
    Preset {
        name: "huggingface",
        host: Some("huggingface.co"),
        header: "Authorization",
        sigv4: false,
        var: "HF_TOKEN",
        rules: &[(READ, &["/*"])],
        docs: "https://huggingface.co/docs/hub/security-tokens",
    },
    Preset {
        name: "replicate",
        host: Some("api.replicate.com"),
        header: "Authorization",
        sigv4: false,
        var: "REPLICATE_API_TOKEN",
        rules: &[
            (
                &["POST"],
                &[
                    "/v1/predictions",
                    "/v1/predictions/*/cancel",
                    "/v1/models/*/*/predictions",
                    "/v1/deployments/*/*/predictions",
                ],
            ),
            (
                READ,
                &[
                    "/v1/predictions/*",
                    "/v1/models/*",
                    "/v1/deployments/*",
                    "/v1/collections/*",
                    "/v1/trainings/*",
                    "/v1/hardware",
                    "/v1/account",
                ],
            ),
        ],
        docs: "https://replicate.com/docs/reference/http",
    },
    Preset {
        name: "elevenlabs",
        host: Some("api.elevenlabs.io"),
        header: "xi-api-key",
        sigv4: false,
        var: "ELEVENLABS_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/v1/text-to-speech/*",
                    "/v1/speech-to-speech/*",
                    "/v1/speech-to-text",
                    "/v1/sound-generation",
                ],
            ),
            (
                READ,
                &[
                    "/v1/voices/*",
                    "/v2/voices/*",
                    "/v1/models",
                    "/v1/user",
                    "/v1/user/subscription",
                    "/v1/history/*",
                ],
            ),
        ],
        docs: "https://elevenlabs.io/docs/api-reference/authentication",
    },
    Preset {
        name: "tavily",
        host: Some("api.tavily.com"),
        header: "Authorization",
        sigv4: false,
        var: "TAVILY_API_KEY",
        rules: &[
            (&["POST"], &["/search", "/extract", "/crawl", "/map"]),
            (READ, &["/usage"]),
        ],
        docs: "https://docs.tavily.com/documentation/api-reference/introduction",
    },
    Preset {
        name: "exa",
        host: Some("api.exa.ai"),
        header: "x-api-key",
        sigv4: false,
        var: "EXA_API_KEY",
        rules: &[
            (
                &["POST"],
                &[
                    "/search",
                    "/contents",
                    "/findSimilar",
                    "/answer",
                    "/chat/completions",
                    "/research/v1",
                ],
            ),
            (READ, &["/research/v1/*"]),
        ],
        docs: "https://docs.exa.ai/reference/getting-started",
    },
    Preset {
        name: "gcp",
        host: None,
        header: "Authorization",
        sigv4: false,
        var: "CLOUDSDK_AUTH_ACCESS_TOKEN",
        rules: &[(&[], &[])],
        docs: "https://cloud.google.com/sdk/docs/authorizing",
    },
    Preset {
        name: "azure",
        host: None,
        header: "Authorization",
        sigv4: false,
        var: "AZURE_ACCESS_TOKEN",
        rules: &[(&[], &[])],
        docs: "https://learn.microsoft.com/entra/identity-platform/v2-oauth2-client-creds-grant-flow",
    },
    Preset {
        name: "github-app",
        host: None,
        header: "Authorization",
        sigv4: false,
        var: "GH_TOKEN",
        rules: &[(&[], &[])],
        docs: "https://docs.github.com/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-as-a-github-app-installation",
    },
    Preset {
        name: "aws",
        host: None,
        header: "Authorization",
        sigv4: true,
        var: "AWS_ACCESS_KEY_ID",
        rules: &[(&[], &[])],
        docs: "https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv.html",
    },
];

pub fn find(state: &Path, name: &str) -> Res<&'static Preset> {
    if let Some(p) = PRESETS.iter().find(|p| p.name == name) {
        return Ok(p);
    }
    if let Some(text) =
        saved_name(name).and_then(|_| fs::read_to_string(state.join(SAVED).join(name)).ok())
    {
        return Ok(leak(parse_saved(name, &text)?));
    }
    let names: Vec<String> = PRESETS
        .iter()
        .map(|p| p.name.to_string())
        .chain(saved(state).into_iter().map(|s| s.name))
        .collect();
    Err(format!(
        "unknown provider {name}: use one of {}",
        names.join(", ")
    ))
}

pub fn named_in(state: &Path, secret: &str) -> Option<&'static Preset> {
    if let Ok(p) = find(state, secret) {
        return Some(p);
    }
    let lower = secret.to_ascii_lowercase();
    let words: Vec<&str> = lower.split(|c: char| !c.is_ascii_alphanumeric()).collect();
    PRESETS
        .iter()
        .map(|p| p.name.to_string())
        .chain(saved(state).into_iter().map(|s| s.name))
        .find(|n| words.contains(&n.as_str()))
        .and_then(|n| find(state, &n).ok())
}

pub const SAVED: &str = "presets";

pub struct Saved {
    pub name: String,
    pub host: String,
    pub header: String,
    pub var: String,
    pub docs: String,
    pub rules: Vec<Rule>,
}

pub fn saved_name(name: &str) -> Option<&str> {
    let ok = (1..=40).contains(&name.len())
        && name.starts_with(|c: char| c.is_ascii_lowercase())
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
    ok.then_some(name)
}

pub fn parse_saved(name: &str, text: &str) -> Res<Saved> {
    let bad = |why: String| format!("saved preset {name}: {why}");
    let mut s = Saved {
        name: String::new(),
        host: String::new(),
        header: String::new(),
        var: String::new(),
        docs: String::new(),
        rules: vec![],
    };
    for line in text.lines().filter(|l| !l.is_empty()) {
        let (key, value) = line
            .split_once(' ')
            .ok_or_else(|| bad(format!("line {line:?} has no value")))?;
        let field = match key {
            "preset" => &mut s.name,
            "host" => &mut s.host,
            "header" => &mut s.header,
            "var" => &mut s.var,
            "docs" => &mut s.docs,
            "pick" => continue,
            "rule" => {
                let mut f = value.split(' ');
                let (Some(_group), Some(methods), Some(paths), None) =
                    (f.next(), f.next(), f.next(), f.next())
                else {
                    return Err(bad(format!("rule {value:?}: write GROUP METHODS PATHS")));
                };
                let methods: Vec<String> = methods.split(',').map(String::from).collect();
                if methods.iter().any(|m| {
                    !(1..=16).contains(&m.len()) || !m.bytes().all(|b| b.is_ascii_uppercase())
                }) {
                    return Err(bad(format!(
                        "rule {value:?}: methods are uppercase words, such as GET,HEAD"
                    )));
                }
                let paths = paths
                    .split(',')
                    .map(|p| crate::clean("path", p))
                    .collect::<Res<Vec<_>>>()
                    .map_err(bad)?;
                s.rules.push(Rule { methods, paths });
                continue;
            }
            _ => return Err(bad(format!("unknown line {key:?}"))),
        };
        if !field.is_empty() {
            return Err(bad(format!("two {key} lines")));
        }
        *field = value.to_string();
    }
    if s.name != name {
        return Err(bad(format!("it names itself {:?}", s.name)));
    }
    crate::clean("host", &s.host).map_err(bad)?;
    crate::clean("header", &s.header).map_err(bad)?;
    if let Some(problem) = vp_machine::var_problem(&s.var) {
        return Err(bad(problem));
    }
    if s.docs.is_empty()
        || s.docs.contains(char::is_whitespace)
        || s.docs.contains(char::is_control)
    {
        return Err(bad("no docs line".into()));
    }
    if s.rules.is_empty() {
        return Err(bad("it allows nothing: turn a pick line into a rule, or generate it again with --allow GROUP".into()));
    }
    Ok(s)
}

fn leak(s: Saved) -> &'static Preset {
    static LOADED: Mutex<Vec<(String, &'static Preset)>> = Mutex::new(vec![]);
    let key = format!(
        "{}\n{}\n{}\n{}\n{}\n{:?}",
        s.name,
        s.host,
        s.header,
        s.var,
        s.docs,
        crate::encode_rules(&s.rules)
    );
    let mut loaded = LOADED.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, p)) = loaded.iter().find(|(k, _)| *k == key) {
        return p;
    }
    let text = |v: String| -> &'static str { Box::leak(v.into_boxed_str()) };
    let list = |v: Vec<String>| -> &'static [&'static str] {
        Box::leak(
            v.into_iter()
                .map(text)
                .collect::<Vec<_>>()
                .into_boxed_slice(),
        )
    };
    let rules = s
        .rules
        .into_iter()
        .map(|r| (list(r.methods), list(r.paths)))
        .collect::<Vec<_>>();
    let p: &'static Preset = Box::leak(Box::new(Preset {
        name: text(s.name),
        host: Some(text(s.host)),
        header: text(s.header),
        sigv4: false,
        var: text(s.var),
        rules: Box::leak(rules.into_boxed_slice()),
        docs: text(s.docs),
    }));
    loaded.push((key, p));
    p
}

pub fn saved(state: &Path) -> Vec<Saved> {
    let mut names: Vec<String> = fs::read_dir(state.join(SAVED))
        .map(|d| {
            d.filter_map(|e| e.ok()?.file_name().into_string().ok())
                .filter(|n| saved_name(n).is_some())
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names
        .into_iter()
        .filter(|n| !PRESETS.iter().any(|p| p.name == n))
        .filter_map(|n| {
            match fs::read_to_string(state.join(SAVED).join(&n))
                .map_err(|e| e.to_string())
                .and_then(|t| parse_saved(&n, &t))
            {
                Ok(s) => Some(s),
                Err(e) => {
                    eprintln!("vp: {e}");
                    None
                }
            }
        })
        .collect()
}

impl Preset {
    pub fn rules(
        &self,
        methods: Vec<String>,
        paths: Vec<String>,
        read_only: bool,
    ) -> Res<Vec<Rule>> {
        let own = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let methods = if read_only { own(READ) } else { methods };
        let narrow = |m: Vec<String>| {
            if m.is_empty() || methods.is_empty() {
                if m.is_empty() { methods.clone() } else { m }
            } else {
                m.into_iter().filter(|m| methods.contains(m)).collect()
            }
        };
        let mut out = vec![];
        for (m, ps) in self.rules {
            let m = narrow(own(m));
            if !methods.is_empty() && m.is_empty() {
                continue;
            }
            let ps = match paths.is_empty() {
                true => own(ps),
                false if ps.is_empty() => paths.clone(),
                false => {
                    let mut kept: Vec<String> = vec![];
                    for want in &paths {
                        for p in ps.iter().filter_map(|q| within(q, want)) {
                            if !kept.contains(&p) {
                                kept.push(p);
                            }
                        }
                    }
                    if kept.is_empty() {
                        continue;
                    }
                    kept
                }
            };
            out.push(Rule {
                methods: m,
                paths: ps,
            });
        }
        if out.is_empty() {
            let what = if methods.is_empty() {
                "nothing".to_string()
            } else {
                format!("no {}", methods.join(", "))
            };
            let under = if paths.is_empty() {
                String::new()
            } else {
                format!(" under {}", paths.join(", "))
            };
            return Err(format!(
                "the {} preset allows {what}{under}; a preset's rules only narrow, so drop --provider and name the host, header and rules yourself",
                self.name
            ));
        }
        Ok(out)
    }
}

fn is_literal(seg: &str) -> bool {
    !seg.contains(['*', '?', '[', '\\'])
}

fn seg_within(a: &str, b: &str) -> Option<String> {
    match (a, b) {
        _ if a == b => Some(a.to_string()),
        ("*", b) if !b.is_empty() => Some(b.to_string()),
        (a, "*") if !a.is_empty() => Some(a.to_string()),
        (a, b) if !a.is_empty() && is_literal(a) && glob(b, a) => Some(a.to_string()),
        (a, b) if !b.is_empty() && is_literal(b) && glob(a, b) => Some(b.to_string()),
        _ => None,
    }
}

pub fn within(rule: &str, want: &str) -> Option<String> {
    let (qb, qsub) = rule.strip_suffix("/*").map_or((rule, false), |b| (b, true));
    let (pb, psub) = want.strip_suffix("/*").map_or((want, false), |b| (b, true));
    let (q, p): (Vec<&str>, Vec<&str>) = (qb.split('/').collect(), pb.split('/').collect());
    if (q.len() < p.len() && !qsub) || (p.len() < q.len() && !psub) {
        return None;
    }
    let mut out = vec![];
    for i in 0..q.len().max(p.len()) {
        out.push(match (q.get(i), p.get(i)) {
            (Some(a), Some(b)) => seg_within(a, b)?,
            (Some(a), None) | (None, Some(a)) => a.to_string(),
            (None, None) => unreachable!(),
        });
    }
    let sub = match q.len().cmp(&p.len()) {
        std::cmp::Ordering::Greater => qsub,
        std::cmp::Ordering::Less => psub,
        std::cmp::Ordering::Equal => qsub && psub,
    };
    let joined = out.join("/");
    Some(if sub {
        format!("{joined}/*")
    } else if joined.is_empty() {
        "/".into()
    } else {
        joined
    })
}

pub fn glob(pat: &str, s: &str) -> bool {
    fn go(p: &[char], s: &[char]) -> bool {
        match p.first() {
            None => s.is_empty(),
            Some('*') => (0..=s.len()).any(|k| go(&p[1..], &s[k..])),
            Some('?') => !s.is_empty() && go(&p[1..], &s[1..]),
            Some('[') => {
                let Some(&c) = s.first() else { return false };
                let (neg, mut i) = if p.get(1) == Some(&'^') {
                    (true, 2)
                } else {
                    (false, 1)
                };
                let (mut hit, mut n) = (false, 0);
                loop {
                    match p.get(i) {
                        None => return false,
                        Some(']') if n > 0 => break,
                        _ => {}
                    }
                    let lo = match p.get(i) {
                        Some('\\') => {
                            i += 1;
                            *p.get(i).unwrap_or(&']')
                        }
                        Some(&ch) if ch != ']' && ch != '-' => ch,
                        _ => return false,
                    };
                    i += 1;
                    let hi = if p.get(i) == Some(&'-') {
                        i += 1;
                        let h = match p.get(i) {
                            Some('\\') => {
                                i += 1;
                                *p.get(i).unwrap_or(&']')
                            }
                            Some(&ch) if ch != ']' && ch != '-' => ch,
                            _ => return false,
                        };
                        i += 1;
                        h
                    } else {
                        lo
                    };
                    hit |= lo <= c && c <= hi;
                    n += 1;
                }
                hit != neg && go(&p[i + 1..], &s[1..])
            }
            Some('\\') => p.get(1).is_some_and(|e| s.first() == Some(e)) && go(&p[2..], &s[1..]),
            Some(c) => s.first() == Some(c) && go(&p[1..], &s[1..]),
        }
    }
    go(
        &pat.chars().collect::<Vec<_>>(),
        &s.chars().collect::<Vec<_>>(),
    )
}

pub fn list(state: &Path) {
    println!("PROVIDER\tHOST\tPLACEMENT\tVAR\tRULES\tDOCS");
    for p in PRESETS {
        let placement = if p.sigv4 {
            "SigV4".to_string()
        } else {
            format!("header {}", p.header)
        };
        let rules = crate::fmt_rules(&p.rules(vec![], vec![], false).unwrap_or_default());
        println!(
            "{}\t{}\t{placement}\t{}\t{rules}\t{}",
            p.name,
            p.host.unwrap_or("(--host required)"),
            p.var,
            p.docs
        );
    }
    for s in saved(state) {
        println!(
            "{}\t{}\theader {}\t{}\t{}\t{} (saved)",
            s.name,
            s.host,
            s.header,
            s.var,
            crate::fmt_rules(&s.rules),
            s.docs
        );
    }
}
