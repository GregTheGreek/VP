# Connecting OAuth and API-token services

How to connect Linear, Slack, Google Workspace, Microsoft 365, Atlassian, Notion, Sentry, Vercel and Cloudflare to your broker. Each recipe uses your own app or token. VP ships no shared app and no client ID.

> **Status: partially verified.** `vp connect oauth2` is implemented. Linear, Slack and Google's Desktop flow with read-only Drive access were verified against the real providers on 2026-11-25; other API recipes remain **Not yet run**. The provider facts come from the provider's own docs, read on 2026-11-25 and linked from each recipe.

## Which kind of credential

Use the simplest credential that works:

- **An API or personal token** where the provider offers a scoped one: Notion, Atlassian, Sentry, Vercel and Cloudflare. Save it in your password manager, add it with `vp secret add NAME <reference>` and grant it like any other key. Nothing renews it, so note its expiry date.
- **OAuth** where there is no good token: Linear, Slack user tokens, Google Workspace and Microsoft 365. You create an app in the provider's console, then `vp connect oauth2` signs you in once. The broker keeps the access and refresh tokens in your store and renews them itself. Machines only ever get a placeholder.
- **A ChatGPT plan** for Codex: no app to create; see [ChatGPT plan](#chatgpt-plan-codex-sign-in).

## How the sign-in comes back

`vp connect oauth2` prints `Open <URL>`. You open it in any browser, sign in and approve. The provider then sends the browser to the app's redirect URI with a one-time code. VP gets the code one of two ways:

- **Loopback** (the default, except with `--preset linear` when `VP_UI_URL` is HTTPS; then the broker callback is the default): the redirect is `http://127.0.0.1:8790/callback` (Slack and Microsoft 365 use `http://localhost:8790/callback`, see their recipes). If the browser runs on the broker, VP's listener catches it. If not, the page fails to load. Copy that page's whole address and paste it into the waiting `vp connect`, or into the owner page. The code is useless without the PKCE secret that only the waiting `vp connect` holds.
- **Broker:** the redirect is `$VP_UI_URL/oauth/NAME/callback`, the owner page's `ts.net` HTTPS address. The browser has to reach the broker over your tailnet, and the provider never does. It only works for providers that accept an HTTPS redirect for your kind of app. The `slack` and `google` presets refuse it. Whether any provider accepts a `ts.net` host is still untested. With `--no-tailnet`, use loopback.

**From the owner page:** Secrets, **+ Connect an account**, does the same without the broker's terminal. Pick the provider, or give an OAuth server's issuer URL, then the client ID and, if the app has one, the client secret. The scopes come filled in for each preset (Linear: `read` and `write`; Slack: the manifest's; Google: read-only Drive); remove any your app doesn't have, or add more. For an issuer URL, most servers need none. The form shows the redirect URI to register. With the Linear preset or an issuer URL and an HTTPS owner page, the browser comes back to the owner page by itself. With Slack and Google, it ends on the loopback page that doesn't load: paste its address into the box the form shows. Either way, the grant sheet opens on the new connection. When renewal fails for good, the connection's row has **Reconnect**, which signs in again with the same app and scopes; machines keep their grants.

Register exactly the redirect URI the recipe names. Most providers compare it character by character, including the host and the port.

The redirected URL contains a short-lived authorization code. Paste it only into the waiting `vp connect` process or the authenticated owner page, never into chat or logs.

**Additional callback and scheduler verification, 2026-11-25:** an isolated broker completed PKCE against the fake issuer through a disposable, publicly trusted HTTPS tunnel. Only that flow's callback route was exposed; the owner page, APIs, other callback routes and POST requests were unreachable. Wrong or missing state was refused without ending the waiting flow, the valid callback completed sign-in, and replay was refused. The same broker automatically rotated and persisted an eight-second token pair twice before expiry, without a manual refresh; each replaced refresh token was rejected by the issuer. The tunnel and test services were stopped afterward. This proves the HTTPS callback transport and short-lived-token scheduler against the fake issuer. No production tailnet, broker or hosted relay was changed.

**Real Linear over HTTPS, 2026-11-26:** the existing private app, with the disposable `trycloudflare.com` callback added as a second redirect beside the loopback one and client credentials still disabled, completed a read-only PKCE sign-in with `--callback broker`. The browser returned straight to the HTTPS callback and VP finished with no pasted address. Tokens were stored in the real 1Password test vault, and a child under `vp run` received only a placeholder and authenticated a GraphQL `viewer` query through the real proxy; a GET outside the POST-only grant was refused. The active tokens and service-account credential were absent from checked state, service logs, listings and owner API responses. The tunnel and test services were stopped, the isolated machine grants revoked and the temporary redirect removed from the app afterward. So Linear accepts a public HTTPS broker callback. It does not prove acceptance of a `ts.net` hostname, which stays unverified.

## Linear (OAuth)

**Verified against the real provider on 2026-11-25.** A private app completed PKCE with only its client ID, the `read` scope and `http://127.0.0.1:8790/callback`, pasted from a browser on another machine. Access and refresh tokens went to the real 1Password test vault. Two consecutive refreshes rotated and persisted the refresh token; each renewed access token authenticated a read-only GraphQL `viewer` query. A child under `vp run` received a placeholder and authenticated the same query through iron-proxy's real 1Password source, including after another refresh and reload. A GET outside the POST-only grant was refused. The active tokens and service-account credential were absent from the checked broker state, service logs, listings and owner API responses. No client secret, write scope or production broker was used. Sources: [OAuth 2.0](https://linear.app/developers/oauth-2-0-authentication), [app manifests](https://linear.app/developers/oauth-app-manifests).

The real connection also renewed through `vp serve` without `vp connect refresh`: only the isolated test broker's local renewal deadline was advanced, not Linear's actual 24-hour token lifetime. The scheduler persisted the rotated pair in 1Password, restored the provider-reported lifetime, and reloaded the proxy. Placeholder-authenticated `viewer` queries worked before and after renewal, and the out-of-grant GET remained denied. A fresh leak check passed, then the test services were stopped and their local machine token and grants revoked.

Linear's OAuth documentation lists authorization-code and client-credentials flows, but supplies no device-authorization endpoint. An RFC 8628 grant probe against the real token endpoint with this app's client ID and a nonexistent device code returned HTTP 400 `invalid_client` ("cannot retrieve client credentials"). That response does not establish whether a device grant is supported. No real Linear device sign-in is claimed; client credentials remain disabled and are not a substitute for that test.

Access tokens last 24 hours. Each refresh returns a new refresh token, good for 30 days. The broker refreshes daily, so the connection lasts as long as the broker runs. No client secret is needed with PKCE.

1. Open this link while signed in to Linear. It fills in the app form for you:

   ```text
   https://linear.app/settings/api/applications/new?distribution=private&developer.name=vp&oauth.client_name=vp%20broker&oauth.client_uri=https%3A%2F%2Fgithub.com%2FGregTheGreek%2FVP&oauth.redirect_uris=http%3A%2F%2F127.0.0.1%3A8790%2Fcallback&oauth.grant_types=authorization_code
   ```

   For the broker callback, add a second redirect URI first, `$VP_UI_URL/oauth/linear/callback`, as another `oauth.redirect_uris=` parameter. Without it, add `--callback loopback` in step 3 when `VP_UI_URL` is HTTPS.
2. Create the app and copy its client ID. You don't need the client secret.
3. On the broker:

   ```sh
   vp connect oauth2 linear --preset linear --client-id <CLIENT_ID> --scope read --scope write
   ```

   For narrower access, use `--scope read --scope issues:create --scope comments:create` instead of `write`.
4. Grant it:

   ```sh
   vp grant linear --machine laptop --provider linear
   ```

   The agent sends `Authorization: Bearer $LINEAR_API_KEY`. OAuth tokens need the `Bearer` prefix, and personal API keys don't.

Still unverified: whether a non-admin can create the app, whether a different loopback port is accepted, and whether Linear accepts a `ts.net` broker callback (it accepts a public HTTPS one, see above). The verified run used the exact registered loopback URI.

## Slack (OAuth, user token)

**Verified against the real provider on 2026-11-25.** A PKCE user-token app completed sign-in with only its client ID, `team:read` and the exact registered `http://localhost:8790/callback`, handed back from a remote browser. The 12-hour access token and refresh token went to the real 1Password test vault. Two consecutive refreshes rotated and persisted both tokens; the initial and renewed access tokens authenticated the read-only `team.info` API for the same workspace. A child under `vp run`, with vault and management credentials removed, received only a placeholder and authenticated the same GET through iron-proxy's real 1Password source before and after each refresh. POST outside the GET-only grant was refused. The initial and renewed tokens and service-account credential were absent from checked state, service logs, listings and owner API responses. Test services were stopped and the isolated machine token and grants revoked afterward. No client secret, bot scopes, message access or production broker was used. The 30-day refresh-token boundary and its reset behavior remain untested. Sources: [PKCE](https://docs.slack.dev/authentication/using-pkce), [installing with OAuth](https://docs.slack.dev/authentication/installing-with-oauth), [token rotation](https://docs.slack.dev/authentication/using-token-rotation), [manifest reference](https://docs.slack.dev/reference/app-manifest), [Free plan limits](https://slack.com/help/articles/115002422943-Usage-limits-for-free-workspaces).

This gets a **user token**: the agent acts as you, and its messages show your name. With a `localhost` redirect, Slack gives no bot scopes and asks for no client secret.

Limits to know:

- Access tokens last 12 hours. On a PKCE app, refresh tokens expire after 30 days. Until the first month of use, we don't know whether each refresh resets that, or whether you must sign in again every month.
- Turning on PKCE can't be undone without Slack support. Make a new app for VP.
- A Free workspace holds at most 10 apps and integrations, and this app counts as one.

1. Go to [api.slack.com/apps](https://api.slack.com/apps), choose **Create New App**, then **From a manifest**, pick the workspace and paste this. VP will print the same manifest. Remove the scopes the agent doesn't need.

   ```json
   {
     "display_information": { "name": "vp broker" },
     "oauth_config": {
       "redirect_urls": ["http://localhost:8790/callback"],
       "scopes": {
         "user": [
           "channels:history", "groups:history", "im:history", "mpim:history",
           "channels:read", "groups:read", "im:read", "mpim:read",
           "users:read", "chat:write", "reactions:read", "reactions:write",
           "files:write", "search:read", "team:read", "emoji:read"
         ]
       },
       "pkce_enabled": true
     },
     "settings": {
       "org_deploy_enabled": false,
       "socket_mode_enabled": false,
       "token_rotation_enabled": true
     }
   }
   ```

   The redirect is `localhost`, not `127.0.0.1`. Slack's docs count only `localhost` as a desktop redirect, which needs no client secret. Slack also treats the two as different hosts, so the URI must match exactly.
2. Don't click **Install to Workspace**. That makes a token you don't need. Copy the client ID from **Basic Information**.
3. On the broker. Without `--scope`, VP asks for every user scope in the manifest it prints; if you removed some from the app, pass the ones you kept:

   ```sh
   vp connect oauth2 slack --preset slack --client-id <CLIENT_ID> \
     --redirect-uri http://localhost:8790/callback \
     --scope channels:history --scope channels:read --scope users:read --scope chat:write
   ```

4. Grant it:

   ```sh
   vp grant slack --machine laptop --provider slack
   ```

   The token goes in `SLACK_BOT_TOKEN`, the preset's variable, even though it's a user token. Add `--var SLACK_USER_TOKEN` if the agent's tool reads that instead.

## Google Workspace (OAuth, Desktop client)

**Desktop OAuth with Drive verified against the real provider on 2026-11-25; Gmail and Calendar not yet run.** A Desktop client completed PKCE with its client ID, supplied client secret, `https://www.googleapis.com/auth/drive.metadata.readonly` and `http://127.0.0.1:8790/callback`, handed back from a remote browser. The 3,599-second access token, refresh token and client secret went to the real 1Password test vault. The initial token and tokens from two consecutive refreshes authenticated a read-only Drive `about` request for the same account; the stored refresh token stayed unchanged and usable. A child under `vp run`, with vault and management credentials removed, received only a placeholder and authenticated the same GET through iron-proxy's real 1Password source before and after each refresh. POST outside the GET-only grant was refused. Initial and refreshed tokens, the client secret and service-account credential were absent from checked state, service logs, listings and owner API responses. Test services were stopped and the isolated machine token and grants revoked afterward. No files were read or changed. The app's audience/publication settings and long-term refresh expiry were not verified; an External app in Testing still has the seven-day limit below. Sources: [Desktop apps](https://developers.google.com/identity/protocols/oauth2/native-app), [refresh token expiry](https://developers.google.com/identity/protocols/oauth2), [when verification is not needed](https://support.google.com/cloud/answer/13464323), [Drive quotas](https://developers.google.com/workspace/drive/api/guides/quotas).

Access tokens last about an hour. Refresh tokens don't rotate. One dies after 6 months unused, when you revoke access, when you change your password (with Gmail scopes), or when you create more than 100 for the same app.

**Don't leave the app in Testing.** An External app in Testing gets refresh tokens that die after 7 days. Use one of these:

- **Personal mode:** only your own Google Account can use the app. It needs no verification and shows no warning screen. You choose it once, when you create the project, and it can't be changed later.
- **External, In production, unverified:** fine for you and a few people you know (under 100 users). Google shows an "unverified app" warning that you click through.
- **Internal:** if the account belongs to a Google Workspace organization and the project is owned by it.

1. In the [Google Cloud console](https://console.cloud.google.com/), create a project (for Personal mode, start from the [Personal mode page](https://console.cloud.google.com/auth/overview/personal)). Enable the APIs you need, such as Gmail, Calendar and Drive.
2. Under **Google Auth Platform**, set the audience as above, then add the scopes under **Data access**.
3. Under **Clients**, create a client of type **Desktop app**. A Desktop client registers no redirect URI and accepts `http://127.0.0.1` on any port. Copy the client ID and the client secret.
4. On the broker:

   ```sh
   vp connect oauth2 google --preset google --client-id <CLIENT_ID> --client-secret-stdin \
     --scope https://www.googleapis.com/auth/gmail.readonly \
     --scope https://www.googleapis.com/auth/calendar.readonly
   ```

   Paste the client secret as the first line. Although Google's documentation describes Desktop apps as public clients, the tested client's refresh without its client secret returned HTTP 400 `invalid_request`, `client_secret is missing.` Keep `--client-secret-stdin` for this verified setup. The secret sits in your store with the tokens and is never granted.
5. Grant it. VP has no Google preset, and each API has its own host. A machine can hold one grant per variable, so name a different variable for each host:

   ```sh
   vp grant google --machine laptop --host gmail.googleapis.com --var GMAIL_TOKEN --method GET --path '/gmail/v1/users/me/*'
   vp grant google --machine laptop --host www.googleapis.com --var GCAL_TOKEN --method GET --path '/calendar/v3/*'
   ```

The verified Drive-only token was refused by Gmail's profile endpoint and Calendar's calendar-list endpoint with HTTP 403 `ACCESS_TOKEN_SCOPE_INSUFFICIENT`. Those checks need new read-only consent, not a new app. Enable the APIs in the same test project and approve the Gmail and Calendar scopes above; include `https://www.googleapis.com/auth/drive.metadata.readonly` too if keeping the existing Drive access. Do not treat successful Drive access as verification of either API.

**From 2027-02-01**, Google's quota page says: "AI agents or similar access tools calling Google Workspace data must use MCP servers instead of REST APIs. Starting on that date, AI agents calling REST APIs directly are limited to Standard Tier quotas, regardless of tier." Your own project's Standard Tier is likely enough for one owner. To move to Google's MCP servers, grant their hosts instead, such as `drivemcp.googleapis.com` for Drive. Whether VP counts as an "AI agent" is unclear.

## Microsoft 365 (OAuth, public client)

**Not yet run.** Sources: [authorization code flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow), [redirect URI rules](https://learn.microsoft.com/en-us/entra/identity-platform/reply-url), [desktop app registration](https://learn.microsoft.com/en-us/entra/identity-platform/scenario-desktop-app-registration), [refresh tokens](https://learn.microsoft.com/en-us/entra/identity-platform/refresh-tokens), [access tokens](https://learn.microsoft.com/en-us/entra/identity-platform/access-tokens).

A desktop (public client) app needs no secret: Microsoft says public clients "must not use secrets or certificates when redeeming an authorization code". Access tokens last 60 to 90 minutes. Each refresh returns a new refresh token, good for 90 days. A password change or an admin can revoke it.

1. In the [Entra admin center](https://entra.microsoft.com/), go to **App registrations**, then **New registration**. Name it `vp broker`. For supported account types, choose your organization only, unless you sign in with a personal Microsoft account.
2. Under **Authentication**, choose **Add a platform**, then **Mobile and desktop applications**. Add the custom redirect URI `http://localhost:8790/callback`.
   - Microsoft prefers `127.0.0.1`, but its portal doesn't accept `http://127.0.0.1`. That form can only be added by editing the app's manifest, so this recipe uses `localhost`.
   - Don't register it under **Single-page application**: those refresh tokens die after 24 hours.
3. Under **API permissions**, add Microsoft Graph delegated permissions: `offline_access` (without it there's no refresh token), `User.Read`, and what the agent needs, such as `Mail.Read` or `Calendars.Read`. Your organization may require an admin to consent.
4. From **Overview**, copy the **Application (client) ID** and the **Directory (tenant) ID**. Microsoft's URLs include the tenant, so this recipe gives them in full instead of a preset. For personal accounts, use `consumers` as the tenant.
5. On the broker:

   ```sh
   vp connect oauth2 m365 --client-id <CLIENT_ID> \
     --auth-url https://login.microsoftonline.com/<TENANT_ID>/oauth2/v2.0/authorize \
     --token-url https://login.microsoftonline.com/<TENANT_ID>/oauth2/v2.0/token \
     --redirect-uri http://localhost:8790/callback \
     --scope offline_access --scope User.Read --scope Mail.Read
   ```

6. Grant it:

   ```sh
   vp grant m365 --machine laptop --host graph.microsoft.com --var MS_GRAPH_TOKEN --method GET --path '/v1.0/me/*'
   ```

Unknown until the first run: whether a refresh without `scope` returns a token for the consented scopes.

## Atlassian: Jira and Confluence (API token)

**Not yet run.** Sources: [API tokens](https://support.atlassian.com/atlassian-account/docs/manage-api-tokens-for-your-atlassian-account/), [Basic auth](https://developer.atlassian.com/cloud/jira/platform/basic-auth-for-rest-apis/), [cloud ID](https://support.atlassian.com/jira/kb/retrieve-my-atlassian-sites-cloud-id), [OAuth 2.0 (3LO)](https://developer.atlassian.com/cloud/jira/platform/oauth-2-3lo-apps/).

Use an API token, not OAuth. Atlassian's OAuth needs the client secret on every sign-in and every refresh. Atlassian also says apps that "instruct customers to create individual 3LO apps" break its rules. A token you make for your own scripts is the use Atlassian documents. Tokens expire after 1 to 365 days, and you choose when.

The client sends the token with HTTP Basic auth, your Atlassian email as the user and the placeholder as the password. The proxy swaps the placeholder.

**Simplest: a token without scopes, with the `jira` preset.**

1. At [id.atlassian.com → Security → API tokens](https://id.atlassian.com/manage-profile/security/api-tokens), choose **Create API token**, name it, pick an expiry and copy it.
2. On the broker:

   ```sh
   vp secret add jira op:op://<vault>/<item>/<field>
   vp grant jira --machine laptop --provider jira --host <SITE>.atlassian.net
   ```

**Narrower: a token with scopes.** These work only through `api.atlassian.com/ex/jira/<CLOUD_ID>`, which the `jira` preset doesn't cover, so the grant spells out its rules.

1. Choose **Create API token with scopes**, pick Jira (or Confluence) and scopes such as `read:jira-work` and `read:jira-user`. Save it in your password manager.
2. Find the cloud ID at `https://<SITE>.atlassian.net/_edge/tenant_info`.
3. On the broker:

   ```sh
   vp secret add jira op:op://<vault>/<item>/<field>
   vp grant jira --machine laptop --host api.atlassian.com --var JIRA_API_TOKEN --method GET --path '/ex/jira/<CLOUD_ID>/rest/api/3/*'
   ```

   For Confluence, grant `/ex/confluence/<CLOUD_ID>/*` with another `--var`.

## Notion (personal access token)

**Not yet run.** Source: [personal access tokens](https://developers.notion.com/guides/connections-and-tokens/personal-access-tokens).

A personal access token acts as you, with your page permissions. You don't share pages with a connection. Who can create one depends on the plan:

- **Free:** only workspace owners, and this can't be changed.
- **Plus:** every member.
- **Business and Enterprise:** owners by default, and an admin can allow more people.

1. Open [notion.so/developers/tokens](https://www.notion.so/developers/tokens) and choose **New token**. Give it the **Notion API** capability and an expiry of 7 days to 1 year (the default is 1 year). Save it in your password manager.
2. On the broker, add it by its reference:

   ```sh
   vp secret add notion op:op://<vault>/<item>/<field>
   vp grant notion --machine laptop --provider notion
   ```

## Sentry (auth token)

**Not yet run.** Source: [auth tokens](https://docs.sentry.io/account/auth-tokens/).

- A **personal token** acts as you, with scopes you choose. Make one at [sentry.io → User settings → Personal Tokens](https://sentry.io/settings/account/api/auth-tokens/), with `org:read`, `project:read` and `event:read`. Add `project:releases` for releases and uploads.
- Save the token in your password manager, then add it by its reference.
- An **organization token** suits CI (releases and source maps), and its permissions are fixed.

```sh
vp secret add sentry op:op://<vault>/<item>/<field>
vp grant sentry --machine laptop --provider sentry
```

For an EU organization, add `--host de.sentry.io`.

## Vercel (access token)

**Not yet run.** Source: [access tokens](https://vercel.com/docs/rest-api/reference/welcome).

At [vercel.com/account/tokens](https://vercel.com/account/tokens), name the token and set its **Scope** to one team, or one project (narrowest), not Full Account. Then pick an expiry, and save the token in your password manager.

```sh
vp secret add vercel op:op://<vault>/<item>/<field>
vp grant vercel --machine laptop --provider vercel
```

A full-account token needs `?teamId=` on requests for a team's resources.

## Cloudflare (API token)

**Not yet run.** Source: [create an API token](https://developers.cloudflare.com/fundamentals/api/get-started/create-token/).

1. At [dash.cloudflare.com → My Profile → API Tokens](https://dash.cloudflare.com/profile/api-tokens/), choose **Create Token**. Start from the **Read all resources** template, or build one with only the accounts, zones and permissions the agent needs.
2. Only the broker sends the real token. If the broker has a fixed public IP address, put it in **Client IP Address Filtering**. Set an expiry, and save the token in your password manager.
3. On the broker, add it by its reference:

   ```sh
   vp secret add cloudflare op:op://<vault>/<item>/<field>
   vp grant cloudflare --machine laptop --provider cloudflare
   ```

## ChatGPT plan (Codex sign-in)

Lets Codex on your machines run on a ChatGPT plan instead of an OpenAI API key. It uses the Codex CLI's own device sign-in (OpenAI's client `app_EMoamEEZ73f0CkXaXp7hrann`), so there is no app to register.

1. On the owner page: Secrets, **Sign in with ChatGPT**. The connection is named `chatgpt` (`chatgpt-2` and so on when that name is taken). Or on the broker: `vp connect oauth2 chatgpt --preset chatgpt`.
2. Open https://auth.openai.com/codex/device in any browser, sign in to ChatGPT, enter the code and approve. The page or the command finishes by itself, within 15 minutes.
3. Grant it: `vp grant chatgpt --machine <m> --provider chatgpt`, or from the grant sheet that opens. Then [set up Codex on the machine](../install/README.md#codex).

The broker trades the approval for an access token, a refresh token and the plan's account ID, keeps the tokens in your store like any connection and renews them before the access token's expiry. OpenAI's refresh tokens work once, so only the broker may refresh. The connection's token is bound to `chatgpt.com`, and the `chatgpt` grant preset allows `GET` and `POST` on `/backend-api/codex/*`. The proxy adds `chatgpt-account-id` itself, only to requests that carry that grant's placeholder (iron-proxy patch 0027). When OpenAI stops taking the refresh token (`refresh_token_reused`, `refresh_token_expired` or `refresh_token_invalidated`), the row shows **Reconnect**, which asks for a new code and keeps every grant.

This is one person's ChatGPT plan used by every machine you grant it to, through a sign-in OpenAI made for the Codex CLI. OpenAI hasn't said whether its terms allow that outside Codex; decide that before you grant it widely.

**Status:** checked end to end against a stand-in for auth.openai.com and chatgpt.com (`tests/smoke/38-oauth2.sh`). **Not yet run** against a real ChatGPT plan.

## When a connection dies

The owner page and `/api/state` show each OAuth connection's last error from the provider, such as `invalid_grant`, and when its refresh token was issued. Sign in again with the same `vp connect oauth2` line. Common causes:

| Provider | Usual cause |
| --- | --- |
| Google | The app is still in Testing (7 days), or the refresh token was unused for 6 months. |
| Slack | The 30-day refresh-token limit on PKCE apps. |
| Linear | The broker was off for over 30 days, so the refresh token expired. |
| Microsoft 365 | A password change or admin revocation, or 90 days unused. |
| Atlassian, Notion, Vercel, Cloudflare, Sentry | The token's expiry date passed. Make a new one, save it in your password manager in place of the old one, and VP reads the new value on the next request. |
