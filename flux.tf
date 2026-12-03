resource "kubernetes_namespace" "flux_system_namespace" {
  count = var.flux_config.enable ? 1 : 0
  metadata {
    name = "flux-system"
  }
  depends_on = [time_sleep.wait_for_aks_api_dns_propagation]
}

resource "kubernetes_secret" "flux_github_app" {
  count = var.flux_config.enable ? 1 : 0
  metadata {
    name      = "flux-github-app-secret"
    namespace = kubernetes_namespace.flux_system_namespace[0].metadata.0.name
  }

  data = {
    githubAppID             = var.github_app_id
    githubAppInstallationID = var.github_app_installation_id
    githubAppPrivateKey     = data.vault_generic_secret.githubappkey_cred.0.data["value"]
  }

  type = "Opaque"
}

resource "helm_release" "flux_operator" {
  count      = var.flux_config.enable ? 1 : 0
  name       = lookup(var.charts.flux-operator, "name", "flux-operator")
  chart      = lookup(var.charts.flux-operator, "name", "flux-operator")
  version    = lookup(var.charts.flux-operator, "version", "")
  repository = "./install"
  namespace  = kubernetes_namespace.flux_system_namespace[0].metadata.0.name

  wait    = true
  timeout = 300
  set {
    name  = "web.config.baseURL"
    value = var.flux_baseURL
  }
  set {
    name  = "image.repository"
    value = "${var.acr_name}.azurecr.io/ghcr.io/controlplaneio-fluxcd/flux-operator"
  }
  set {
    name  = "web.config.authentication.type"
    value = "OAuth2"
  }
  set {
    name  = "web.config.authentication.oauth2.provider"
    value = "OIDC"
  }
  set {
    name  = "web.config.authentication.oauth2.clientID"
    value = var.flux_oauth2_clientid
  }
  set {
    name  = "web.config.authentication.oauth2.clientSecret"
    value = var.flux_oauth2_clientsecret
  }
  set {
    name  = "web.config.authentication.oauth2.impersonation.groups"
    value = "claims.groups"
  }
  set {
    name  = "web.config.authentication.oauth2.impersonation.username"
    value = "claims.preferred_username"
  }
  set {
    name  = "web.config.authentication.oauth2.issuerURL"
    value = "https://login.microsoftonline.com/${var.flux_oauth2_tenantid}/v2.0"
  }
  set {
    name  = "web.config.authentication.oauth2.scopes[0]"
    value = "openid"
  }

  set {
    name  = "web.config.authentication.oauth2.scopes[1]"
    value = "profile"
  }

  set {
    name  = "web.config.authentication.oauth2.scopes[2]"
    value = "email"
  }

  depends_on = [
    null_resource.download_charts,
    kubernetes_namespace.flux_system_namespace
  ]
}

resource "helm_release" "flux_instance" {
  count      = var.flux_config.enable ? 1 : 0
  depends_on = [helm_release.flux_operator]

  name       = lookup(var.charts.flux-instance, "name", "flux-instance")
  chart      = lookup(var.charts.flux-instance, "name", "flux-instance")
  version    = lookup(var.charts.flux-instance, "version", "")
  repository = "./install"
  namespace  = kubernetes_namespace.flux_system_namespace[0].metadata.0.name
  wait       = true
  timeout    = 300

  // Configure the Flux components and kustomize patches.
  values = [
    templatefile("${path.module}/manifests/flux-instance-value/components.yaml", {
      workload_identity_client_ids = var.workload_identity_client_ids
    })
  ]

  // Configure the Flux distribution, cluster type and Git sync.
  // NOTE: Make sure in cpp-helm-chart for flux-instance this value "instance.distribution.artifact" is commented out.
  // we need to comment that mainly when you want to install a specific version of flux
  set {
    name  = "instance.distribution.version"
    value = var.flux_version
  }
  set {
    name  = "instance.distribution.registry"
    value = "${var.acr_name}.azurecr.io/ghcr.io/fluxcd"
  }
  set {
    name  = "instance.cluster.type"
    value = var.cluster_type
  }
  set {
    name  = "instance.cluster.size"
    value = var.cluster_size
  }
  set {
    name  = "instance.sync.kind"
    value = "GitRepository"
  }
  set {
    name  = "instance.sync.url"
    value = var.git_url
  }
  set {
    name  = "instance.sync.path"
    value = var.flux_config.git_path
  }
  set {
    name  = "instance.sync.ref"
    value = var.git_ref
  }
  set {
    name  = "instance.sync.provider"
    value = "github"
  }
  set {
    name  = "instance.sync.pullSecret"
    value = "flux-github-app-secret"
  }
  set {
    name  = "healthcheck.enabled"
    value = "true"
    type  = "auto"
  }
  set {
    name  = "healthcheck.image.repository"
    value = "${var.acr_name}.azurecr.io/ghcr.io/controlplaneio-fluxcd/flux-operator-cli"
  }

}

resource "kubectl_manifest" "install_flux_virtualservice_manifests" {
  count = var.flux_config.enable ? 1 : 0
  yaml_body = templatefile("${path.module}/manifests/flux-instance-value/virtualservice_flux.yaml", {
    namespace        = "flux-system"
    gateway          = "istio-ingress-mgmt/istio-ingressgateway-mgmt"
    flux_hostnames   = var.flux_hostnames
    flux_destination = "${helm_release.flux_operator[0].name}"
  })
  depends_on = [
    helm_release.flux_operator,
    helm_release.flux_instance,
    kubectl_manifest.install_istio_ingress_gateway_mgmt_manifests
  ]
}

locals {
  flux_aks_group_subjects = [
    {
      kind = "Group"
      name = azuread_group.aks_reader.object_id
    },
    {
      kind = "Group"
      name = azuread_group.aks_contributor.object_id
    }
  ]

  # When restricted, only the full-access groups (e.g. PlatOps) keep the read-all flux-web-user role
  flux_clusterrolebinding = {
    flux-web-user = {
      subjects = var.flux_web_user_restricted ? [
        for id in var.flux_web_user_full_access_group_ids : {
          kind = "Group"
          name = id
        }
      ] : local.flux_aks_group_subjects
    }
  }

  flux_restricted_clusterrolebinding = {
    flux-web-user-restricted = {
      subjects = local.flux_aks_group_subjects
    }
  }
}

resource "kubectl_manifest" "flux_clusterrolebinding_view" {
  count = var.flux_config.enable ? 1 : 0
  yaml_body = templatefile("${path.module}/manifests/flux-instance-value/clusterrolebinding_flux.yaml", {
    flux_clusterrolebinding = local.flux_clusterrolebinding
  })
  depends_on = [
    helm_release.flux_operator,
    helm_release.flux_instance,
    azuread_group.aks_reader,
    azuread_group.aks_contributor
  ]
}

resource "kubectl_manifest" "flux_web_user_restricted_clusterrole" {
  count     = var.flux_config.enable && var.flux_web_user_restricted ? 1 : 0
  yaml_body = file("${path.module}/manifests/flux-instance-value/clusterrole_flux_web_user_restricted.yaml")
  depends_on = [
    helm_release.flux_operator
  ]
}

resource "kubectl_manifest" "flux_clusterrolebinding_restricted" {
  count = var.flux_config.enable && var.flux_web_user_restricted ? 1 : 0
  yaml_body = templatefile("${path.module}/manifests/flux-instance-value/clusterrolebinding_flux.yaml", {
    flux_clusterrolebinding = local.flux_restricted_clusterrolebinding
  })
  depends_on = [
    kubectl_manifest.flux_web_user_restricted_clusterrole,
    azuread_group.aks_reader,
    azuread_group.aks_contributor
  ]
}
