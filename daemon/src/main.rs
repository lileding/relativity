use clap::Parser;
use relativityd::config::{install_service, uninstall_service, Cli, Command, DaemonConfig, ServiceAction};
use relativityd::harness::HarnessRegistry;
use relativityd::mux::Hub;
use relativityd::store::SqliteStore;
use relativityd::transport::ws::build_router;
use std::net::SocketAddr;
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let cli = Cli::parse();
    let config = DaemonConfig::from_args(cli.common)?;

    match cli.command.unwrap_or(Command::Run) {
        Command::Pair => {
            config.print_pairing_banner();
            return Ok(());
        }
        Command::Service { action } => {
            match action {
                ServiceAction::Install => install_service(&config)?,
                ServiceAction::Uninstall => uninstall_service()?,
            }
            return Ok(());
        }
        Command::Run => {}
    }

    let store = SqliteStore::open(&config.db_path)?;
    let registry = HarnessRegistry::load_or_discover(&config.config_dir);
    let hub = Hub::start(config.clone(), registry, store);
    let app = build_router(hub);

    let addr: SocketAddr = format!("{}:{}", config.host, config.port).parse()?;
    let listener = tokio::net::TcpListener::bind(addr).await?;

    config.print_pairing_banner();

    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .await?;

    Ok(())
}
