resource "aws_ecr_repository" "app" {
  name                 = var.github_repo
  image_tag_mutability = "IMMUTABLE"   # a tag, once pushed, can never point at different bytes
  force_delete         = true          # lab only: lets terraform destroy remove images

  image_scanning_configuration { scan_on_push = true }
  encryption_configuration { encryption_type = "KMS" }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 10 app images"
      selection = {
        tagStatus     = "tagged"
        tagPrefixList = ["sha-"]
        countType     = "imageCountMoreThan"
        countNumber   = 10
      }
      action = { type = "expire" }
    }]
  })
}