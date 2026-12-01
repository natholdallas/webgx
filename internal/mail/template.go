package mail

import (
	"html/template"
)

// Style identifies a verification-code email template design.
type Style string

const (
	// StyleShadcn is the default, modelled on shadcn/ui.
	StyleShadcn Style = "shadcn"
	// StyleNaive is modelled on Naive UI.
	StyleNaive Style = "naive"
	// StyleMaterial is modelled on Material Design 3.
	StyleMaterial Style = "material"
	// StyleApple is modelled on Apple's iOS/macOS design language.
	StyleApple Style = "apple"
)

// DefaultStyle is the template used when the caller does not pick one.
const DefaultStyle = StyleShadcn

// verificationCodeTpls maps every style to its pre-parsed template.
var verificationCodeTpls = map[Style]*template.Template{
	StyleShadcn:   shadcnVerificationCodeTpl,
	StyleNaive:    naiveVerificationCodeTpl,
	StyleMaterial: materialVerificationCodeTpl,
	StyleApple:    appleVerificationCodeTpl,
}

// shadcnVerificationCodeTpl is the shadcn/ui-styled verification code email.
var shadcnVerificationCodeTpl = template.Must(template.New("vcode-shadcn").Parse(shadcnVerificationCodeHTML))

// naiveVerificationCodeTpl is the Naive UI-styled verification code email.
var naiveVerificationCodeTpl = template.Must(template.New("vcode-naive").Parse(naiveVerificationCodeHTML))

// materialVerificationCodeTpl is the Material Design 3-styled verification code email.
var materialVerificationCodeTpl = template.Must(template.New("vcode-material").Parse(materialVerificationCodeHTML))

// appleVerificationCodeTpl is the Apple-styled verification code email.
var appleVerificationCodeTpl = template.Must(template.New("vcode-apple").Parse(appleVerificationCodeHTML))

// shadcnVerificationCodeHTML is a minimal neutral card; the code chip is the
// only emphasised surface.
const shadcnVerificationCodeHTML = `<!DOCTYPE html>
<html>
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light">
  <title>{{.AppName}}</title>
</head>
<body data-template="shadcn" style="margin:0;padding:0;background:#f4f4f5;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#f4f4f5;">
    <tr>
      <td align="center" style="padding:48px 16px;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:560px;background:#ffffff;border:1px solid #e4e4e7;border-radius:12px;font-family:ui-sans-serif, system-ui, -apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;color:#09090b;overflow:hidden;">
          <tr>
            <td style="padding:40px;">
              <p style="margin:0 0 8px;font-family:ui-sans-serif, system-ui, -apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:12px;font-weight:600;letter-spacing:0.1em;text-transform:uppercase;color:#71717a;">{{.AppName}}</p>
              <h1 style="margin:0 0 16px;font-family:ui-sans-serif, system-ui, -apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:24px;line-height:1.25;font-weight:600;color:#09090b;">Verify your email</h1>
              <p style="margin:0 0 28px;font-family:ui-sans-serif, system-ui, -apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:15px;line-height:1.6;color:#71717a;">Hi {{.Name}}, use the code below to verify your email address.</p>
              <div style="margin:0 0 28px;padding:20px 16px;background:#fafafa;border:1px solid #e4e4e7;border-radius:8px;text-align:center;font-family:ui-monospace, SFMono-Regular, Menlo, Consolas, &quot;Liberation Mono&quot;, monospace;font-size:34px;font-weight:700;letter-spacing:8px;color:#09090b;">{{.Code}}</div>
              <p style="margin:0;font-family:ui-sans-serif, system-ui, -apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:13px;line-height:1.6;color:#71717a;">This code expires in 5 minutes. If you didn't request it, you can safely ignore this email.</p>
            </td>
          </tr>
          <tr>
            <td style="padding:20px 40px 28px;border-top:1px solid #e4e4e7;font-family:ui-sans-serif, system-ui, -apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:12px;line-height:1.5;color:#a1a1aa;">&copy; {{.AppName}}</td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
`

// naiveVerificationCodeHTML adds a green top bar and the Naive UI primary
// colour on the code chip.
const naiveVerificationCodeHTML = `<!DOCTYPE html>
<html>
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light">
  <title>{{.AppName}}</title>
</head>
<body data-template="naive" style="margin:0;padding:0;background:#f7f8fa;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#f7f8fa;">
    <tr>
      <td align="center" style="padding:48px 16px;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:560px;background:#ffffff;border:1px solid #efeff5;border-radius:4px;font-family:-apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;color:#333639;overflow:hidden;">
          <tr><td style="height:4px;background:#18a058;font-size:0;line-height:0;">&nbsp;</td></tr>
          <tr>
            <td style="padding:36px;">
              <p style="margin:0 0 8px;font-family:-apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:12px;font-weight:600;letter-spacing:0.1em;text-transform:uppercase;color:#18a058;">{{.AppName}}</p>
              <h1 style="margin:0 0 16px;font-family:-apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:22px;line-height:1.25;font-weight:600;color:#333639;">Verify your email</h1>
              <p style="margin:0 0 28px;font-family:-apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:15px;line-height:1.6;color:#767c82;">Hi {{.Name}}, use the code below to verify your email address.</p>
              <div style="margin:0 0 28px;padding:18px 16px;background:#f0f9eb;border:1px solid #cde9c1;border-radius:3px;text-align:center;font-family:ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;font-size:34px;font-weight:700;letter-spacing:6px;color:#18a058;">{{.Code}}</div>
              <p style="margin:0;font-family:-apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:13px;line-height:1.6;color:#767c82;">This code expires in 5 minutes. If you didn't request it, you can safely ignore this email.</p>
            </td>
          </tr>
          <tr>
            <td style="padding:20px 36px 28px;border-top:1px solid #efeff5;font-family:-apple-system, &quot;Segoe UI&quot;, Roboto, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:12px;line-height:1.5;color:#a1a7ad;">&copy; {{.AppName}}</td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
`

// materialVerificationCodeHTML is the rounded Material 3 card with a light
// weight heading and the purple tonal code chip.
const materialVerificationCodeHTML = `<!DOCTYPE html>
<html>
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light">
  <title>{{.AppName}}</title>
</head>
<body data-template="material" style="margin:0;padding:0;background:#fef7ff;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#fef7ff;">
    <tr>
      <td align="center" style="padding:48px 16px;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:560px;background:#ffffff;border:none;border-radius:28px;font-family:Roboto, &quot;Segoe UI&quot;, Arial, sans-serif;color:#1d1b20;overflow:hidden;">
          <tr>
            <td style="padding:40px 40px 32px;">
              <p style="margin:0 0 8px;font-family:Roboto, &quot;Segoe UI&quot;, Arial, sans-serif;font-size:12px;font-weight:600;letter-spacing:0.1em;text-transform:uppercase;color:#6750a4;">{{.AppName}}</p>
              <h1 style="margin:0 0 16px;font-family:Roboto, &quot;Segoe UI&quot;, Arial, sans-serif;font-size:26px;line-height:1.25;font-weight:400;color:#1d1b20;letter-spacing:-0.01em;">Verify your email</h1>
              <p style="margin:0 0 28px;font-family:Roboto, &quot;Segoe UI&quot;, Arial, sans-serif;font-size:15px;line-height:1.6;color:#49454f;">Hi {{.Name}}, use the code below to verify your email address.</p>
              <div style="margin:0 0 28px;padding:22px 16px;background:#e8def8;border:none;border-radius:16px;text-align:center;font-family:ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;font-size:34px;font-weight:700;letter-spacing:6px;color:#1d1b20;">{{.Code}}</div>
              <p style="margin:0;font-family:Roboto, &quot;Segoe UI&quot;, Arial, sans-serif;font-size:13px;line-height:1.6;color:#49454f;">This code expires in 5 minutes. If you didn't request it, you can safely ignore this email.</p>
            </td>
          </tr>
          <tr>
            <td style="padding:20px 40px 28px;border-top:1px solid #e7e0ec;font-family:Roboto, &quot;Segoe UI&quot;, Arial, sans-serif;font-size:12px;line-height:1.5;color:#79747e;">&copy; {{.AppName}}</td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
`

// appleVerificationCodeHTML is the cool-gray, tightly tracked Apple layout with
// a subtle filled code chip.
const appleVerificationCodeHTML = `<!DOCTYPE html>
<html>
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light">
  <title>{{.AppName}}</title>
</head>
<body data-template="apple" style="margin:0;padding:0;background:#f5f5f7;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#f5f5f7;">
    <tr>
      <td align="center" style="padding:48px 16px;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:560px;background:#ffffff;border:none;border-radius:18px;font-family:-apple-system, BlinkMacSystemFont, &quot;SF Pro Text&quot;, &quot;Helvetica Neue&quot;, Arial, sans-serif;color:#1d1d1f;overflow:hidden;">
          <tr>
            <td style="padding:44px 44px 36px;">
              <p style="margin:0 0 8px;font-family:-apple-system, BlinkMacSystemFont, &quot;SF Pro Text&quot;, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:12px;font-weight:600;letter-spacing:0.1em;text-transform:uppercase;color:#0071e3;">{{.AppName}}</p>
              <h1 style="margin:0 0 16px;font-family:-apple-system, BlinkMacSystemFont, &quot;SF Pro Text&quot;, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:28px;line-height:1.25;font-weight:600;color:#1d1d1f;letter-spacing:-0.02em;">Verify your email</h1>
              <p style="margin:0 0 28px;font-family:-apple-system, BlinkMacSystemFont, &quot;SF Pro Text&quot;, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:15px;line-height:1.6;color:#6e6e73;">Hi {{.Name}}, use the code below to verify your email address.</p>
              <div style="margin:0 0 28px;padding:24px 16px;background:#f5f5f7;border:1px solid #d2d2d7;border-radius:12px;text-align:center;font-family:ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;font-size:34px;font-weight:700;letter-spacing:12px;color:#1d1d1f;">{{.Code}}</div>
              <p style="margin:0;font-family:-apple-system, BlinkMacSystemFont, &quot;SF Pro Text&quot;, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:13px;line-height:1.6;color:#6e6e73;">This code expires in 5 minutes. If you didn't request it, you can safely ignore this email.</p>
            </td>
          </tr>
          <tr>
            <td style="padding:20px 44px 28px;border-top:1px solid #d2d2d7;font-family:-apple-system, BlinkMacSystemFont, &quot;SF Pro Text&quot;, &quot;Helvetica Neue&quot;, Arial, sans-serif;font-size:12px;line-height:1.5;color:#86868b;">&copy; {{.AppName}}</td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
`
