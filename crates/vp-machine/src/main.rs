fn main() -> std::process::ExitCode {
    vp_machine::quit_when_stdout_closes();
    vp_machine::cli::main()
}
