import 'dart:io';

import 'package:flutter/widgets.dart';

/// L'immagine nel file [path].
ImageProvider? localFileImage(String path) => FileImage(File(path));
