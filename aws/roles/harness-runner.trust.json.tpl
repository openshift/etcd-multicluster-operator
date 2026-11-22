{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AccountRootAssume",
      "Effect": "Allow",
      "Principal": {"AWS": "arn:aws:iam::${ACCOUNT_ID}:root"},
      "Action": "sts:AssumeRole"
    }
  ]
}
