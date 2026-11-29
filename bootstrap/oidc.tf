resource "aws_iam_openid_connect_provider" "default" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_role" "github_ci" {
  name = "github_ci"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRoleWithWebIdentity"
        Effect = "Allow"
        Principal = {
          Federated = aws_iam_openid_connect_provider.default.arn
        }
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          },
          StringLike = {
            "token.actions.githubusercontent.com:sub" = "repo:tls123qq@184481720/aws-infra-practice-project@1354436779:*"
          }
        }
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "github_ci_policy" {
  role       = aws_iam_role.github_ci.id
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}