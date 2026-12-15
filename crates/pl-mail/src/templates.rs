//! CE's email templates (lib/plausible_web/templates/email/*.heex and layout/base_email),
//! with the same subjects, tags and wording. `base_url` is BASE_URL without a trailing slash.

use crate::Email;

pub const PRODUCT: &str = "Plausible CE";

pub struct Ctx<'a> {
    pub base_url: &'a str,
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

/// Very small HTML-to-text for the plain part: links become "text (url)".
fn to_text(html: &str) -> String {
    let mut out = String::new();
    let mut rest = html.replace("<br /><br />", "\n\n").replace("<br />", "\n");
    while let Some(start) = rest.find("<a href=\"") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 9..];
        let url_end = after.find('"').unwrap_or(0);
        let url = after[..url_end].to_string();
        let text_start = after.find('>').map(|i| i + 1).unwrap_or(0);
        let text_end = after.find("</a>").unwrap_or(after.len());
        out.push_str(after[text_start..text_end].trim());
        out.push_str(&format!(" ({url})"));
        rest = after[(text_end + 4).min(after.len())..].to_string();
    }
    out.push_str(&rest);
    // Drop any remaining tags; list items and table rows become lines.
    let out = out
        .replace("<li>", "- ")
        .replace("</tr>", "\n")
        .replace("</td><td", " </td><td");
    let mut plain = String::with_capacity(out.len());
    let mut in_tag = false;
    for ch in out.chars() {
        match ch {
            '<' => in_tag = true,
            '>' if in_tag => in_tag = false,
            c if !in_tag => plain.push(c),
            _ => {}
        }
    }
    let lines: Vec<String> = plain.lines().map(|l| l.trim().to_string()).collect();
    let mut compact: Vec<String> = vec![];
    for l in lines {
        if l.is_empty() && compact.last().is_some_and(|p: &String| p.is_empty()) {
            continue;
        }
        compact.push(l);
    }
    compact
        .join("\n")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
}

fn greet(name: Option<&str>) -> String {
    match name.and_then(|n| n.split_whitespace().next()) {
        Some(first) => format!("Hey {},", esc(first)),
        None => "Hey,".into(),
    }
}

fn build(c: &Ctx, to: &str, name: Option<&str>, subject: String, tag: &str, body: String) -> Email {
    let html = format!(
        "{}<br /><br />\n{}<br /><br />\n-- <br /><br />\n<a href=\"{u}\">{u}</a><br />\n",
        greet(name),
        body,
        u = esc(c.base_url)
    );
    Email {
        to: to.into(),
        subject,
        text: to_text(&html),
        html,
        tag: tag.into(),
    }
}

fn link(href: &str, text: &str) -> String {
    format!("<a href=\"{}\">{}</a>", esc(href), text)
}

pub fn activation(c: &Ctx, to: &str, name: Option<&str>, code: &str) -> Email {
    build(c, to, name, format!("{code} is your Plausible email verification code"), "activation-email",
        format!("Enter {} to verify your email address. This code will expire in 4 hours. <br /><br />\nIf you didn’t try to sign up for Plausible Analytics, you can safely ignore this email.", esc(code)))
}

pub fn welcome(c: &Ctx, to: &str, name: Option<&str>) -> Email {
    build(c, to, name, "Welcome to Plausible".into(), "welcome-email", format!(
        "Welcome to Plausible.<br /><br />\nYou can go from signup to seeing your first visitor in just a few minutes.<br /><br />\nAdd your site and start tracking. That's it.<br /><br />\nOnce installed, your dashboard will start updating in real time. No cookies. No consent banners. No configuration required.<br /><br />\nIf you need help installing Plausible, see our integration guide:<br />\n{}<br /><br />\n{}<br /><br /> Enjoy exploring Plausible.",
        link("https://plausible.io/docs/troubleshoot-integration", "https://plausible.io/docs/troubleshoot-integration"),
        link(c.base_url, "Open your Plausible dashboard")))
}

pub fn password_reset(c: &Ctx, to: &str, reset_link: &str) -> Email {
    build(c, to, None, "Plausible password reset".into(), "password-reset-email", format!(
        "{}\nto reset your Plausible Analytics password.<br /><br />\nThis link will expire in 1 hour. If you don't use it by then, you can request another password reset link.<br /><br /> If you didn't request a password reset, you can safely ignore this email.\nYour password won't change unless you reset it using the link above.",
        link(reset_link, "Click here")))
}

pub fn two_factor_enabled(c: &Ctx, to: &str, name: Option<&str>) -> Email {
    build(
        c,
        to,
        name,
        "Plausible Two-Factor Authentication enabled".into(),
        "two-factor-enabled-email",
        "Two-Factor Authentication is now enabled on your account.".into(),
    )
}

/// `PlausibleWeb.Email.force_2fa_enabled/3` (priority email, cannot be unsubscribed from).
pub fn force_2fa_enabled(
    c: &Ctx,
    to: &str,
    name: Option<&str>,
    team: &str,
    enabling_email: &str,
    setup_url: &str,
) -> Email {
    build(
        c,
        to,
        name,
        "Your team now requires 2FA".into(),
        "force-2fa-enabled-email",
        format!(
            "{} has enabled a 2FA requirement for the \"{}\" team.<br /><br />\nPlease\n{}\nto keep access to your team on Plausible. The setup takes about a minute with any authenticator app.<br /><br />\nNeed help? Read our {}\nor reply to this email.",
            esc(enabling_email),
            esc(team),
            link(setup_url, "set up 2FA now"),
            link("https://plausible.io/docs/2fa", "2FA guide")
        ),
    )
}

pub fn two_factor_disabled(c: &Ctx, to: &str, name: Option<&str>) -> Email {
    build(
        c,
        to,
        name,
        "Plausible Two-Factor Authentication disabled".into(),
        "two-factor-disabled-email",
        "Two-Factor Authentication is now disabled on your account.".into(),
    )
}

pub fn new_user_invitation(
    c: &Ctx,
    to: &str,
    invitation_id: &str,
    domain: &str,
    inviter: &str,
) -> Email {
    build(c, to, None, format!("[{PRODUCT}] You've been invited to {domain}"), "new-user-invitation", format!(
        "{} has invited you to join the {} site on {PRODUCT}.\n{}\nto create your account. The link is valid for 48 hours after this email is sent. <br /><br />\nIf this invitation has expired, please contact the person who invited you to ask them to resend it.<br /><br />\nPlausible is a lightweight and open-source website analytics tool. We hope you like our simple and ethical approach to tracking website visitors.",
        esc(inviter), esc(domain), link(&format!("{}/register/invitation/{invitation_id}", c.base_url), "Click here")))
}

pub fn existing_user_invitation(c: &Ctx, to: &str, domain: &str, inviter: &str) -> Email {
    build(c, to, None, format!("[{PRODUCT}] You've been invited to {domain}"), "existing-user-invitation", format!(
        "{} has invited you to the {} site on {PRODUCT}.\n{}\nto view and respond to the invitation. The invitation\nwill expire 48 hours after this email is sent. If this invitation has expired, please contact the person who invited you to ask them to resend it.",
        esc(inviter), esc(domain), link(&format!("{}/sites?__team=none", c.base_url), "Click here")))
}

pub fn new_user_team_invitation(
    c: &Ctx,
    to: &str,
    invitation_id: &str,
    team: &str,
    inviter: &str,
) -> Email {
    build(c, to, None, format!("[{PRODUCT}] You've been invited to \"{team}\" team"), "new-user-team-invitation", format!(
        "{} has invited you to join the \"{}\" team on {PRODUCT}.\n{}\nto create your account. The link is valid for 48 hours after this email is sent. <br /><br />\nIf the invitation has expired, please contact the person who invited you and ask them to send a new one.<br /><br />\nPlausible is a lightweight and open-source website analytics tool. We hope you like our simple and ethical approach to tracking website visitors.",
        esc(inviter), esc(team), link(&format!("{}/register/invitation/{invitation_id}", c.base_url), "Click here")))
}

pub fn existing_user_team_invitation(c: &Ctx, to: &str, team: &str, inviter: &str) -> Email {
    build(c, to, None, format!("[{PRODUCT}] You've been invited to \"{team}\" team"), "existing-user-team-invitation", format!(
        "{} has invited you to the \"{}\" team on {PRODUCT}.\n{}\nto view and respond to the invitation. The invitation\nwill expire 48 hours after this email is sent.",
        esc(inviter), esc(team), link(&format!("{}/sites", c.base_url), "Click here")))
}

pub fn ownership_transfer_request(
    c: &Ctx,
    to: &str,
    invitation_id: &str,
    domain: &str,
    inviter: &str,
    has_account: bool,
) -> Email {
    let action = if has_account {
        format!(
            "{} to view and respond to the invitation.",
            link(&format!("{}/sites", c.base_url), "Click here")
        )
    } else {
        format!("{} to create your account. <br /><br />\nPlausible is a lightweight and open-source website analytics tool. We hope you like our simple and ethical approach to tracking website visitors.",
            link(&format!("{}/register/invitation/{invitation_id}", c.base_url), "Click here"))
    };
    build(c, to, None, format!("[{PRODUCT}] Request to transfer ownership of {domain}"), "ownership-transfer-request", format!(
        "{} has requested to transfer the ownership of {} site on {PRODUCT} to you. Please accept the request within 48 hours.\n{action}",
        esc(inviter), esc(domain)))
}

pub fn guest_invitation_accepted(
    c: &Ctx,
    to: &str,
    invitee: &str,
    domain: &str,
    team_identifier: &str,
) -> Email {
    build(
        c,
        to,
        None,
        format!("[{PRODUCT}] {invitee} accepted your invitation to {domain}"),
        "guest-invitation-accepted",
        format!(
            "{} has accepted your invitation to {}.\n{}\nto view site settings.",
            esc(invitee),
            esc(domain),
            link(
                &format!(
                    "{}/{domain}/settings/general?__team={team_identifier}",
                    c.base_url
                ),
                "Click here"
            )
        ),
    )
}

pub fn team_invitation_accepted(
    c: &Ctx,
    to: &str,
    invitee: &str,
    team: &str,
    team_identifier: &str,
) -> Email {
    build(
        c,
        to,
        None,
        format!("[{PRODUCT}] {invitee} accepted your invitation to \"{team}\" team"),
        "team-invitation-accepted",
        format!(
            "{} has accepted your invitation to \"{}\" team.\n{}\nto view team settings.",
            esc(invitee),
            esc(team),
            link(
                &format!(
                    "{}/settings/team/general?__team={team_identifier}",
                    c.base_url
                ),
                "Click here"
            )
        ),
    )
}

pub fn guest_invitation_rejected(
    c: &Ctx,
    to: &str,
    invitee: &str,
    domain: &str,
    team_identifier: &str,
) -> Email {
    build(
        c,
        to,
        None,
        format!("[{PRODUCT}] {invitee} rejected your invitation to {domain}"),
        "guest-invitation-rejected",
        format!(
            "{} has rejected your invitation to {}.\n{}\nto view site settings.",
            esc(invitee),
            esc(domain),
            link(
                &format!(
                    "{}/{domain}/settings/general?__team={team_identifier}",
                    c.base_url
                ),
                "Click here"
            )
        ),
    )
}

pub fn team_invitation_rejected(
    c: &Ctx,
    to: &str,
    invitee: &str,
    team: &str,
    team_identifier: &str,
) -> Email {
    build(
        c,
        to,
        None,
        format!("[{PRODUCT}] {invitee} rejected your invitation to \"{team}\" team"),
        "team-invitation-rejected",
        format!(
            "{} has rejected your invitation to \"{}\" team.\n{}\nto view team settings.",
            esc(invitee),
            esc(team),
            link(
                &format!(
                    "{}/settings/team/general?__team={team_identifier}",
                    c.base_url
                ),
                "Click here"
            )
        ),
    )
}

pub fn site_member_removed(c: &Ctx, to: &str, name: Option<&str>, domain: &str) -> Email {
    build(c, to, name, format!("[{PRODUCT}] Your access to {domain} dashboard has been revoked"), "site-member-removed", format!(
        "An administrator of {} has removed you as a member. You won't be able to see the stats anymore.<br /><br />\n{}\nto view your sites.",
        esc(domain), link(&format!("{}/sites?__team=none", c.base_url), "Click here")))
}

pub fn team_member_removed(c: &Ctx, to: &str, name: Option<&str>, team: &str) -> Email {
    build(c, to, name, format!("[{PRODUCT}] Your access to \"{team}\" team has been revoked"), "team-member-removed", format!(
        "An administrator of \"{}\" team has removed you as a member. <br /><br />\n{} to view your sites.",
        esc(team), link(&format!("{}/sites?__team=none", c.base_url), "Click here")))
}

pub fn team_member_left(c: &Ctx, to: &str, name: Option<&str>, team: &str) -> Email {
    build(
        c,
        to,
        name,
        format!("[{PRODUCT}] You have left \"{team}\" team"),
        "team-member-left",
        format!(
            "You are no longer a member of \"{}\" team. <br /><br />\n{} to view your sites.",
            esc(team),
            link(&format!("{}/sites?__team=none", c.base_url), "Click here")
        ),
    )
}

pub fn export_success(
    c: &Ctx,
    to: &str,
    name: Option<&str>,
    domain: &str,
    download_url: &str,
    expires_in: Option<&str>,
) -> Email {
    let note = expires_in
        .map(|e| format!("\nNote that this link will expire {}.", esc(e)))
        .unwrap_or_default();
    build(c, to, name, format!("[{PRODUCT}] Your export is now ready for download"), "export-success", format!(
        "Your {PRODUCT} export for {} is now ready for download.\nPlease click {}\nto start the download process.{note}",
        esc(domain), link(download_url, "here")))
}

pub fn export_failure(c: &Ctx, to: &str, name: Option<&str>, domain: &str) -> Email {
    build(c, to, name, format!("[{PRODUCT}] Your export has failed"), "export-failure", format!(
        "Your {PRODUCT} export for {} has encountered an error and was unsuccessful.\nSorry for the trouble this may have caused. <br /><br /> Please attempt to export your data again.",
        esc(domain)))
}

/// `label` is CE's import label, e.g. "CSV"; dates are already formatted as "1 Jan 2024".
pub fn csv_import(
    c: &Ctx,
    to: &str,
    name: Option<&str>,
    domain: &str,
    success: bool,
    label: &str,
    start: &str,
    end: &str,
) -> Email {
    if success {
        build(c, to, name, format!("{label} data imported for {domain}"), "import-success-email", format!(
            "Your CSV import has completed successfully. The Plausible dashboard for {} now contains historical data from {} to {}. <br /><br />\n{}.",
            esc(domain), esc(start), esc(end), link(&format!("{}/{domain}", c.base_url), "View your dashboard")))
    } else {
        build(c, to, name, format!("{label} import failed for {domain}"), "import-failure-email", format!(
            "Unfortunately, your CSV import for {} did not complete successfully. Sorry about that!<br /><br /> Please ensure that your CSV files follow\n{}\nand try the import again.",
            esc(domain), link("https://plausible.io/docs/csv-import#csv-format-guidelines", "our format guidelines")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn activation_matches_ce() {
        let c = Ctx {
            base_url: "https://a.example",
        };
        let e = activation(&c, "x@y.z", Some("Jane Doe"), "1234");
        assert_eq!(e.subject, "1234 is your Plausible email verification code");
        assert!(e.html.starts_with("Hey Jane,"));
        assert!(e.text.contains("Enter 1234 to verify"));
        let r = password_reset(&c, "x@y.z", "https://a.example/password/reset?token=t");
        assert!(r
            .text
            .contains("Click here (https://a.example/password/reset?token=t)"));
    }
}

/// (label, visitors) rows for report lists.
pub type Rows<'a> = &'a [(String, i64)];

fn visitor_list(rows: Rows, prep: &str) -> String {
    rows.iter()
        .map(|(l, v)| {
            format!(
                "<li><b>{v}</b> visitor{} {prep} <b>{}</b></li>",
                if *v > 1 { "s" } else { "" },
                esc(l)
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn spike_notification(
    c: &Ctx,
    to: &str,
    domain: &str,
    current: i64,
    sources: Rows,
    pages: Rows,
    dashboard: Option<&str>,
) -> Email {
    let mut body = format!(
        "There are currently <b>{current}</b>\nvisitors\non <a href=\"https://{d}\">{d}</a>.<br />\n",
        d = esc(domain)
    );
    if !sources.is_empty() {
        body.push_str(&format!(
            "<br /> The top sources for current visitors:<br />\n<ul>\n{}\n</ul>\n",
            visitor_list(sources, "from")
        ));
    }
    body.push_str(&format!(
        "<br /> Your top pages being visited:<br />\n<ul>\n{}\n</ul>\n",
        visitor_list(pages, "on")
    ));
    if let Some(l) = dashboard {
        body.push_str(&format!("<br /> View dashboard {}\n", link(l, "here")));
    }
    body.push_str("<br /><br /> Congrats on the spike in traffic!\n<br /><br /> Plausible CE is funded by our cloud subscribers. If you\n<a href=\"https://plausible.io/?utm_medium=email&amp;utm_source=CE\">enjoy using Plausible</a>\nand know someone who might benefit from it, please spread the word.");
    build(
        c,
        to,
        None,
        format!("Traffic spike on {domain}"),
        "spike-notification",
        body,
    )
}

pub fn drop_notification(
    c: &Ctx,
    to: &str,
    domain: &str,
    current: i64,
    dashboard: Option<&str>,
    installation: Option<&str>,
) -> Email {
    let mut body = format!(
        "We've recorded {current} visitors\non <a href=\"https://{d}\">{d}</a>\nin the last 12 hours.",
        d = esc(domain)
    );
    if let Some(l) = dashboard {
        body.push_str(&format!("<br /><br /> View dashboard {}.", link(l, "here")));
    }
    if let Some(l) = installation {
        body.push_str(&format!(
            "<br /><br /> Something looks off? Please\n{}\nto verify that Plausible has been integrated correctly.",
            link(l, "review your installation")
        ));
    }
    build(
        c,
        to,
        None,
        format!("Traffic drop on {domain}"),
        "drop-notification",
        body,
    )
}

pub struct ReportStats<'a> {
    /// (value, change in percent) as CE's compare: previous_period.
    pub visitors: (i64, Option<i64>),
    pub pageviews: (i64, Option<i64>),
    pub bounce_rate: (i64, Option<i64>),
    pub pages: Rows<'a>,
    pub sources: Rows<'a>,
    pub goals: Rows<'a>,
}

/// CE `stats_report`: subject "<Weekly|Month name> report for <domain>".
pub fn stats_report(
    c: &Ctx,
    to: &str,
    domain: &str,
    report_name: &str,
    date_label: &str,
    s: &ReportStats,
    dashboard: Option<&str>,
    unsubscribe: &str,
) -> Email {
    let change = |ch: Option<i64>| match ch {
        Some(v) if v > 0 => format!(" <span style=\"color:#15803d\">+{v}%</span>"),
        Some(v) if v < 0 => format!(" <span style=\"color:#b91c1c\">{v}%</span>"),
        Some(_) => " <span style=\"color:#6b7280\">0%</span>".into(),
        None => String::new(),
    };
    let table = |title: &str, col: &str, rows: Rows| {
        if rows.is_empty() {
            return String::new();
        }
        let trs: String = rows
            .iter()
            .map(|(l, v)| format!("<tr><td style=\"padding:4px 0\">{}</td><td style=\"text-align:right\">{v}</td></tr>", esc(l)))
            .collect();
        format!("<br /><b>{title}</b><table style=\"width:100%;border-collapse:collapse\"><tr><th style=\"text-align:left\">{col}</th><th style=\"text-align:right\">Visitors</th></tr>{trs}</table>")
    };
    let mut body = format!(
        "{report_name} report for <b>{}</b> ({}):<br /><br />\nUnique visitors: <b>{}</b>{}<br />\nTotal pageviews: <b>{}</b>{}<br />\nBounce rate: <b>{}%</b>{}<br />\n{}{}{}",
        esc(domain),
        esc(date_label),
        s.visitors.0,
        change(s.visitors.1),
        s.pageviews.0,
        change(s.pageviews.1),
        s.bounce_rate.0,
        change(s.bounce_rate.1),
        table("Top sources", "Referrer", s.sources),
        table("Top pages", "Page", s.pages),
        table("Goals", "Goal", s.goals),
    );
    if let Some(d) = dashboard {
        body.push_str(&format!("<br /><br />{}", link(d, "View dashboard")));
    }
    body.push_str(&format!(
        "<br /><br />Don't want to receive these emails? {}.",
        link(unsubscribe, "Unsubscribe")
    ));
    build(
        c,
        to,
        None,
        format!("{report_name} report for {domain}"),
        &format!("{}-report", report_name.to_lowercase()),
        body,
    )
}
