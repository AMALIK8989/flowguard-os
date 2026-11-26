# Authentication Architecture

## Status

Normative for FLOWGUARD authentication implementation.

## Identity model

- Supabase Auth (`auth.users`) is the identity and credential authority.
- `public.users` is an application profile synchronized from `auth.users`; it is never a credential store.
- The canonical user identifier is the Supabase `auth.users.id` UUID.
- Email, password, OTP, MFA, recovery, session and refresh-token lifecycle remain in Supabase Auth.
- The backend never issues, stores or transforms user passwords.

## Trust boundaries

1. The browser authenticates with Supabase Auth and sends only an access token to FLOWGUARD.
2. FastAPI validates the JWT signature, issuer, audience and expiry before creating an identity.
3. Database operations for a user set a transaction-local JWT subject claim derived only from the verified token.
4. Browser-supplied identity, organisation, role, permission and project claims are never trusted.
5. The Supabase `service_role` key is server-only and bypasses RLS.
6. Public API and private API routes are separately governed routers.

## Access-token validation

- Transport is HTTP bearer authentication over HTTPS.
- The backend fetches Supabase JWKS keys and caches them.
- It accepts only configured Supabase issuers and the `authenticated` audience.
- It verifies signature, `exp`, `iat` if present, `iss` and `aud`.
- Missing, malformed, expired or untrusted tokens produce `401` with `WWW-Authenticate: Bearer`.
- Tokens with valid signatures but unknown or suspended users produce `403`.

## API flows

### Sign-in

The browser uses Supabase Auth. FLOWGUARD receives the resulting access token and no password.

### Authenticated request

1. Extract bearer token.
2. Verify JWT and obtain `sub`, email and session metadata.
3. Confirm or synchronize the application profile from `public.users`.
4. Attach a typed `AuthIdentity` to the request.
5. Resolve organisation and permission context only from database records.

### Sign-out

Sign-out occurs through Supabase Auth. FLOWGUARD does not keep server sessions or clear database identity by token alone.

## Browser boundaries

The publishable/anon key may be sent to browsers. The service-role key, database URL and database password may appear only in trusted backend configuration and secrets.

## Security invariants

- Every private route authenticates before authorization.
- Public routes never infer a private identity from request metadata.
- Passwords and refresh tokens are never logged.
- JWT verification failures are never converted into an organisation or permission grant.
- Direct PostgreSQL connections set the subject as a transaction-local claim, never as a persistent role or shared connection state.
