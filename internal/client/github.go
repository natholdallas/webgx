package client

import (
	"errors"
	"fmt"

	"webgx/internal/conf"
)

// githubAPI is the REST base of the GitHub API.
const githubAPI = "https://api.github.com"

type GitHubUser struct {
	ID        int64  `json:"id"`
	Login     string `json:"login"`
	Name      string `json:"name"`
	Email     string `json:"email"`
	AvatarURL string `json:"avatar_url"`
}

type githubEmail struct {
	Email    string `json:"email"`
	Primary  bool   `json:"primary"`
	Verified bool   `json:"verified"`
}

type githubTokenRes struct {
	AccessToken string `json:"access_token"`
	Error       string `json:"error"`
	ErrorDesc   string `json:"error_description"`
}

// GitHubToken exchanges an OAuth authorization code for an access token using
// the configured GitHub client credentials and the registered redirect URI.
func GitHubToken(code, redirectURI string) (string, error) {
	if conf.App.OauthGitHubClientID == "" || conf.App.OauthGitHubClientSecret == "" {
		return "", errors.New("github oauth not configured")
	}
	resp := githubTokenRes{}
	r, err := requestClient().R().
		SetHeader("Accept", "application/json").
		SetFormData(map[string]string{
			"code":          code,
			"client_id":     conf.App.OauthGitHubClientID,
			"client_secret": conf.App.OauthGitHubClientSecret,
			"redirect_uri":  redirectURI,
		}).
		SetResult(&resp).
		Post("https://github.com/login/oauth/access_token")
	if err != nil {
		return "", err
	}
	if r.IsStatusFailure() {
		return "", fmt.Errorf("github token error: %s %s", resp.Error, resp.ErrorDesc)
	}
	if resp.Error != "" {
		return "", fmt.Errorf("github token error: %s %s", resp.Error, resp.ErrorDesc)
	}
	if resp.AccessToken == "" {
		return "", errors.New("github token response missing access token")
	}
	return resp.AccessToken, nil
}

// GitHubUserInfo returns the authenticated GitHub profile. GitHub sends a null
// email when the account keeps it private, so the emails endpoint is consulted
// only in that case; a failure there is not fatal (the login is keyed on the
// numeric ID) and leaves the email empty.
func GitHubUserInfo(token string) (GitHubUser, error) {
	user := GitHubUser{}
	r, err := requestClient().R().
		SetHeaders(githubHeaders(token)).
		SetResult(&user).
		Get(githubAPI + "/user")
	if err != nil {
		return user, err
	}
	if r.IsStatusFailure() {
		return user, fmt.Errorf("github user error: status %d", r.StatusCode())
	}
	if user.Email == "" {
		user.Email = primaryGitHubEmail(token)
	}
	return user, nil
}

func githubHeaders(token string) map[string]string {
	return map[string]string{
		"Accept":               "application/vnd.github+json",
		"Authorization":        "Bearer " + token,
		"User-Agent":           "webgx",
		"X-GitHub-Api-Version": "2022-11-28",
	}
}

// primaryGitHubEmail picks the address to display: the primary verified one
// first, then any verified one, then the primary one.
func primaryGitHubEmail(token string) string {
	var emails []githubEmail
	r, err := requestClient().R().
		SetHeaders(githubHeaders(token)).
		SetResult(&emails).
		Get(githubAPI + "/user/emails")
	if err != nil || r.IsStatusFailure() {
		return ""
	}
	var verified, primary string
	for _, e := range emails {
		if e.Verified && e.Primary {
			return e.Email
		}
		if e.Verified && verified == "" {
			verified = e.Email
		}
		if e.Primary && primary == "" {
			primary = e.Email
		}
	}
	if verified != "" {
		return verified
	}
	return primary
}
