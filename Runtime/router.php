<?php
// Router for PHP's built-in server; mirrors WordPress's default .htaccess.
$root = realpath( $_SERVER['DOCUMENT_ROOT'] );
// Uma só barra no início: em "//x/y" o parse_url() toma "x" pelo domínio, mas o servidor do PHP serviria "/x/y".
$path = rawurldecode( (string) parse_url( preg_replace( '#^/+#', '/', $_SERVER['REQUEST_URI'] ), PHP_URL_PATH ) );
$file = $root . $path;

// O link de partilha também passa por aqui. Recusa ".." (chegava às pastas dos outros sites) e os ficheiros que um visitante
// nunca deve receber: bases de dados, backups, registos, ficheiros ocultos, notas dos agentes. Ignora maiúsculas em Unicode,
// como o disco do Mac; num caminho inválido o preg_match() dá false e também é recusado. O que não existe segue para o WordPress.
if ( preg_match( '#(^|/)\.\.(/|$)#', $path )
	|| ( is_file( $file ) && 0 !== preg_match(
		'#/\.(?!well-known/)'
		. '|^/wp-content/+(database|wpvividbackups|wpvivid_uploads)/'
		. '|\.(log|sql|sqlite|bak)(\.gz|\.zip)?$'
		. '|^/(error_log|[^/]+\.md|wp-config[^/]*(?<!\.php))$#iu',
		$path
	) ) ) {
	http_response_code( 403 );
	exit( 'Forbidden' );
}

if ( '/' !== $path && is_file( $file ) ) {
	if ( 'php' !== strtolower( pathinfo( $file, PATHINFO_EXTENSION ) ) ) {
		return false; // static asset, served by the built-in server
	}
	$script = $path;
} elseif ( is_dir( $file ) && is_file( rtrim( $file, '/' ) . '/index.php' ) ) {
	$script = rtrim( $path, '/' ) . '/index.php';
} else {
	$script = '/index.php';
}

$_SERVER['SCRIPT_NAME']     = $script;
$_SERVER['PHP_SELF']        = $script;
$_SERVER['SCRIPT_FILENAME'] = $root . $script;
chdir( dirname( $root . $script ) );
require $root . $script;
