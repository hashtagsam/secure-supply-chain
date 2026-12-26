output "aws_caller_identity" {value = data.aws_caller_identity.current.account_id}
output "repository_url" { value = aws_ecr_repository.app.repository_url }
output "push_role_arn"  { value = aws_iam_role.push.arn }